const NATIVE_APP_ID = "com.kutomo.polylens";
// content.js pre-chunks to the native TranslationBatcher limits, so one
// translateBatch is a single provider HTTP request bounded by
// AppConstants.translationRequestTimeout (60s). This must exceed that plus
// native/IPC overhead; otherwise a slow-but-successful provider (notably
// OpenRouter) gets killed here while the native call is still in flight.
const NATIVE_MESSAGE_TIMEOUT_MS = 75_000;
// getSettings/saveSettings are local metadata calls that complete in
// milliseconds when the helper is healthy — only translateBatch waits on a
// provider HTTP request and needs the long budget above. A short timeout here
// surfaces a wedged native channel (it happens after rebuilds; only a full
// Safari restart clears it) as a visible error within seconds, instead of the
// popup sitting on "Translating…" for 75 s with no overlay and no message.
const NATIVE_SETTINGS_TIMEOUT_MS = 10_000;
// After an extension rebuild/update, Safari can leave an *orphaned* content
// script from the previous extension instance in the tab: it still receives
// the ping, but its reply channel is dead, so tabs.sendMessage never settles —
// hanging every translate/restore action that goes through ensureContentScript.
// Bound the ping and treat a timeout like "no healthy listener" so we fall
// through to re-injection instead.
const CONTENT_PING_TIMEOUT_MS = 2_000;

const tabArticleDetectionOverrides = new Map();

if (browser.tabs?.onRemoved) {
  browser.tabs.onRemoved.addListener((tabId) => {
    tabArticleDetectionOverrides.delete(tabId);
  });
}

function withTimeout(promise, ms, code, message) {
  return Promise.race([
    promise,
    new Promise((_, reject) => {
      setTimeout(() => {
        const error = new Error(message);
        error.code = code;
        reject(error);
      }, ms);
    })
  ]);
}

async function getActiveTab() {
  const tabs = await browser.tabs.query({ active: true, currentWindow: true });
  return tabs[0];
}

async function ensureContentScript(tabId) {
  let pong;
  try {
    pong = await withTimeout(
      browser.tabs.sendMessage(tabId, { type: "ping" }),
      CONTENT_PING_TIMEOUT_MS,
      "contentPingTimeout",
      "Content script ping timed out."
    );
  } catch {
    pong = undefined;
  }
  if (pong?.ok) {
    return;
  }
  try {
    await browser.scripting.executeScript({
      target: { tabId },
      files: ["readability.js", "content.js"]
    });
  } catch (error) {
    console.warn(`Polylens injection failed: ${error?.message || error}`);
    throw new Error("Polylens can't run on this page. If Safari asks for permission to use it here, allow it and try again.");
  }
}

async function sendToActiveTab(message) {
  const tab = await getActiveTab();
  if (!tab?.id) {
    throw new Error("No active tab is available.");
  }

  await ensureContentScript(tab.id);
  const response = await browser.tabs.sendMessage(tab.id, message);
  if (response === undefined) {
    throw new Error("Polylens content script didn't respond. Try reloading the page.");
  }
  return response;
}

function effectiveArticleDetection(tabId, settings) {
  if (tabId != null && tabArticleDetectionOverrides.has(tabId)) {
    return tabArticleDetectionOverrides.get(tabId);
  }
  return Boolean(settings.articleDetectionEnabled);
}

function recordArticleDetectionOverride(tabId, value) {
  if (tabId == null || typeof value !== "boolean") {
    return;
  }
  tabArticleDetectionOverrides.set(tabId, value);
}

async function getActiveTabArticleDetection() {
  const settings = await getSettings();
  const tab = await getActiveTab();
  const tabId = tab?.id;
  const hasOverride = tabId != null && tabArticleDetectionOverrides.has(tabId);
  return {
    available: true,
    enabled: effectiveArticleDetection(tabId, settings),
    defaultValue: Boolean(settings.articleDetectionEnabled),
    overridden: hasOverride
  };
}

async function setActiveTabArticleDetection(value) {
  const tab = await getActiveTab();
  if (!tab?.id) {
    return { ok: false, error: { code: "noActiveTab", message: "No active tab is available." } };
  }
  if (typeof value !== "boolean") {
    return { ok: false, error: { code: "invalidArgument", message: "Expected a boolean." } };
  }
  recordArticleDetectionOverride(tab.id, value);
  return { ok: true, enabled: value };
}

async function nativeMessage(message) {
  const isTranslate = message?.type === "translateBatch";
  try {
    const response = await withTimeout(
      browser.runtime.sendNativeMessage(NATIVE_APP_ID, message),
      isTranslate ? NATIVE_MESSAGE_TIMEOUT_MS : NATIVE_SETTINGS_TIMEOUT_MS,
      "nativeMessagingTimeout",
      isTranslate
        ? "The native extension did not respond in time."
        : "Safari can't reach the Polylens helper. Quit Safari completely and reopen it."
    );
    if (!response) {
      throw new Error("The native extension did not return a response.");
    }
    if (response.error) {
      const error = new Error(response.error.message || "Translation failed.");
      // content.js decides by code whether to retry on its own.
      error.code = response.error.code;
      throw error;
    }
    return response;
  } catch (error) {
    return {
      ok: false,
      error: {
        code: error?.code || "nativeMessagingFailed",
        message: error?.message || "Unable to reach the native extension."
      }
    };
  }
}

async function getSettings() {
  const response = await nativeMessage({ type: "getSettings" });
  if (response.ok) {
    const settings = response.settings || {};
    if (response.native) settings.native = response.native;
    if (response.hostApp) settings.hostApp = response.hostApp;
    if (response.staleExtension) settings.staleExtension = true;
    return settings;
  }

  // Don't substitute defaults here: they carry no models or keys, so a wedged
  // native channel used to look like the user's setup had vanished ("No model").
  const error = new Error(response.error?.message || "Unable to load settings.");
  error.code = response.error?.code;
  throw error;
}

// Cross-page translation cache mirror. storage.session is memory-backed (it
// never touches disk and dies with the browser session), so persisting page
// text translations here doesn't change the privacy story — it just makes
// reloading or revisiting an article free. The content script keys entries by
// target language + normalized source text and pushes them after each chunk.
const TRANSLATION_CACHE_KEY = "translationCache.v1";
const TRANSLATION_CACHE_MAX_ENTRIES = 2000;

async function loadTranslationCache() {
  try {
    const stored = await browser.storage.session?.get(TRANSLATION_CACHE_KEY);
    return { ok: true, entries: stored?.[TRANSLATION_CACHE_KEY] || {} };
  } catch {
    return { ok: true, entries: {} };
  }
}

async function storeTranslationCacheEntries(entries) {
  if (!entries || typeof entries !== "object") {
    return { ok: false };
  }
  try {
    const stored = await browser.storage.session?.get(TRANSLATION_CACHE_KEY);
    const cache = stored?.[TRANSLATION_CACHE_KEY] || {};
    for (const [key, value] of Object.entries(entries)) {
      if (typeof key !== "string" || typeof value !== "string" || !key || !value) {
        continue;
      }
      // Re-inserting refreshes the key's position so eviction stays LRU-ish.
      delete cache[key];
      cache[key] = value;
    }
    const keys = Object.keys(cache);
    for (let i = 0; i < keys.length - TRANSLATION_CACHE_MAX_ENTRIES; i += 1) {
      delete cache[keys[i]];
    }
    await browser.storage.session?.set({ [TRANSLATION_CACHE_KEY]: cache });
    return { ok: true };
  } catch {
    return { ok: false };
  }
}

async function translateActiveTab(message) {
  const settings = await getSettings();
  const tab = await getActiveTab();
  if (!tab?.id) {
    throw new Error("No active tab is available.");
  }
  if (typeof message?.articleDetectionEnabled === "boolean") {
    recordArticleDetectionOverride(tab.id, message.articleDetectionEnabled);
  }
  await ensureContentScript(tab.id);
  const response = await browser.tabs.sendMessage(tab.id, {
    type: "translateVisiblePage",
    targetLang: settings.targetLanguage,
    scrollTranslationEnabled: true,
    articleDetectionEnabled: effectiveArticleDetection(tab.id, settings)
  });
  if (response === undefined) {
    throw new Error("Polylens content script didn't respond. Try reloading the page.");
  }
  return response;
}

async function startTranslateActiveTab(message) {
  const settings = await getSettings();
  const tab = await getActiveTab();
  if (!tab?.id) {
    throw new Error("No active tab is available.");
  }
  if (typeof message?.articleDetectionEnabled === "boolean") {
    recordArticleDetectionOverride(tab.id, message.articleDetectionEnabled);
  }
  await ensureContentScript(tab.id);
  const response = await browser.tabs.sendMessage(tab.id, {
    type: "startTranslateVisiblePage",
    targetLang: settings.targetLanguage,
    scrollTranslationEnabled: true,
    articleDetectionEnabled: effectiveArticleDetection(tab.id, settings)
  });
  if (response === undefined) {
    throw new Error("Polylens content script didn't respond. Try reloading the page.");
  }
  return response;
}

async function getActiveTabTranslationState() {
  try {
    const tab = await getActiveTab();
    if (!tab?.id) {
      throw new Error("No active tab is available.");
    }
    return await browser.tabs.sendMessage(tab.id, { type: "getTranslationState" });
  } catch (error) {
    return {
      available: false,
      error: error?.message || "Translation state is unavailable."
    };
  }
}

async function restoreActiveTab() {
  return sendToActiveTab({ type: "restoreOriginals" });
}

async function pauseScrollTranslation() {
  return sendToActiveTab({ type: "pauseScrollTranslation" });
}

async function resumeScrollTranslation() {
  const settings = await getSettings();
  const tab = await getActiveTab();
  if (!tab?.id) {
    throw new Error("No active tab is available.");
  }
  await ensureContentScript(tab.id);
  const response = await browser.tabs.sendMessage(tab.id, {
    type: "resumeScrollTranslation",
    targetLang: settings.targetLanguage,
    scrollTranslationEnabled: true,
    articleDetectionEnabled: effectiveArticleDetection(tab.id, settings)
  });
  if (response === undefined) {
    throw new Error("Polylens content script didn't respond. Try reloading the page.");
  }
  return response;
}

async function setActionBadge(text) {
  try {
    await browser.action?.setBadgeText?.({ text });
  } catch {
    // Badge support is best-effort; the console warning still fires.
  }
}

// The keyboard command has no popup to display errors in, so a failure here
// (injection blocked, native channel wedged, …) used to be swallowed entirely
// — the user pressed the shortcut and nothing happened at all. Badge the
// toolbar icon instead; the popup clears it on open.
browser.commands.onCommand.addListener(async (command) => {
  if (command !== "translate-visible-page") {
    return;
  }
  try {
    await translateActiveTab();
    await setActionBadge("");
  } catch (error) {
    console.warn(`Polylens translate command failed: ${error?.message || error}`);
    await setActionBadge("!");
  }
});

browser.runtime.onMessage.addListener((message, sender) => {
  switch (message?.type) {
    case "translateActiveTab":
      return translateActiveTab(message);
    case "startTranslateActiveTab":
      return startTranslateActiveTab(message);
    case "getActiveTabTranslationState":
      return getActiveTabTranslationState();
    case "getActiveTabArticleDetection":
      return getActiveTabArticleDetection();
    case "setActiveTabArticleDetection":
      return setActiveTabArticleDetection(message.enabled);
    case "restoreActiveTab":
      return restoreActiveTab();
    case "pauseScrollTranslation":
      return pauseScrollTranslation();
    case "resumeScrollTranslation":
      return resumeScrollTranslation();
    case "getSettings":
      return getSettings().catch((error) => ({
        ok: false,
        error: { code: error?.code || "settingsUnavailable", message: error?.message }
      }));
    case "saveSettings":
      return nativeMessage({
        type: "saveSettings",
        settings: message.settings
      });
    case "translateBatch":
      return nativeMessage({
        type: "translateBatch",
        segments: message.segments,
        targetLang: message.targetLang,
        sourceLang: message.sourceLang,
        sessionId: message.sessionId,
        cumulativeUsage: message.cumulativeUsage,
        pageContext: message.pageContext
      });
    case "loadTranslationCache":
      return loadTranslationCache();
    case "storeTranslationCache":
      return storeTranslationCacheEntries(message.entries);
    default:
      return undefined;
  }
});
