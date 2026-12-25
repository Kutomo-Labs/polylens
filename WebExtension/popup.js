const targetLanguage = document.getElementById("targetLanguage");
const modelField = document.getElementById("modelField");
const modelSelect = document.getElementById("modelSelect");
const usageState = document.getElementById("usageState");
const usageMeter = document.getElementById("usageMeter");
const translateButton = document.getElementById("translateButton");
const primaryIcon = document.getElementById("primaryIcon");
const primaryLabel = document.getElementById("primaryLabel");
const errorMessage = document.getElementById("errorMessage");
const articleDetectionRow = document.getElementById("articleDetectionRow");
const articleDetectionToggle = document.getElementById("articleDetectionToggle");
const articleModeButton = document.getElementById("articleModeButton");
const visibleModeButton = document.getElementById("visibleModeButton");
const languageField = targetLanguage.closest(".value-card");
const buildFooter = document.getElementById("buildFooter");
const buildToggle = document.getElementById("buildToggle");
const buildDetails = document.getElementById("buildDetails");
const buildDevRow = document.getElementById("buildDevRow");
const lockedHint = document.getElementById("lockedHint");
const buildExtension = document.getElementById("buildExtension");
const buildNative = document.getElementById("buildNative");
const staleBanner = document.getElementById("staleExtensionBanner");
const concurrencyToggle = document.getElementById("concurrencyToggle");
const languageDisplay = document.getElementById("languageDisplay");
const modelProviderDisplay = document.getElementById("modelProviderDisplay");
const chatGPTPlanHint = document.getElementById("chatGPTPlanHint");
const chatGPTUsageLink = document.getElementById("chatGPTUsageLink");
const modelDisplay = document.getElementById("modelDisplay");

const translateIcon = '<svg viewBox="0 0 24 24"><path d="M5 12h14"></path><path d="m13 6 6 6-6 6"></path></svg>';
const restoreIcon = '<svg viewBox="0 0 24 24"><path d="M9 14 4 9l5-5"></path><path d="M4 9h10a6 6 0 0 1 0 12h-2"></path></svg>';

if (buildToggle && buildFooter) {
  buildToggle.addEventListener("click", () => {
    const willShow = buildFooter.hidden;
    buildFooter.hidden = !willShow;
    if (buildDetails) buildDetails.hidden = false;
    buildToggle.setAttribute("aria-expanded", String(willShow));
  });
}

// Diagnostic A/B lever for the Safari worker-wedge investigation: content.js
// reads `translateConcurrency` from storage.local at injection time (default
// 2; see TRANSLATE_CONCURRENCY there). storage.local is served by the browser
// itself, so this works even while the service worker is wedged — which is
// exactly when the toggle is needed.
const DEFAULT_TRANSLATE_CONCURRENCY = 2;

async function renderConcurrencyToggle() {
  if (!concurrencyToggle) return;
  let value = DEFAULT_TRANSLATE_CONCURRENCY;
  try {
    const stored = await browser.storage.local.get("translateConcurrency");
    const candidate = Number(stored?.translateConcurrency);
    if (Number.isInteger(candidate) && candidate >= 1 && candidate <= 4) {
      value = candidate;
    }
  } catch {
    // Unreadable storage — show the default.
  }
  concurrencyToggle.dataset.value = String(value);
  // Diagnostics stay out of sight, except while an override is in effect.
  if (value !== DEFAULT_TRANSLATE_CONCURRENCY && buildDevRow) {
    buildDevRow.hidden = false;
  }
  concurrencyToggle.textContent =
    value === DEFAULT_TRANSLATE_CONCURRENCY ? `${value} (default)` : String(value);
}

// Five taps on the version line reveal the diagnostic row.
let buildDetailsTaps = 0;
buildDetails?.addEventListener("click", () => {
  buildDetailsTaps += 1;
  if (buildDetailsTaps >= 5 && buildDevRow) {
    buildDevRow.hidden = false;
  }
});

concurrencyToggle?.addEventListener("click", async () => {
  const current = Number(concurrencyToggle.dataset.value) || DEFAULT_TRANSLATE_CONCURRENCY;
  try {
    if (current === 1) {
      await browser.storage.local.remove("translateConcurrency");
    } else {
      await browser.storage.local.set({ translateConcurrency: 1 });
    }
  } catch (error) {
    console.warn(error?.message || "Unable to update translate concurrency");
  }
  renderConcurrencyToggle();
});

function showError(message) {
  if (!errorMessage) return;
  const text = (message || "").trim();
  if (!text) {
    clearError();
    return;
  }
  errorMessage.textContent = text;
  errorMessage.title = text;
  errorMessage.hidden = false;
}

function clearError() {
  if (!errorMessage) return;
  errorMessage.textContent = "";
  errorMessage.title = "";
  errorMessage.hidden = true;
}

// Every protective timeout in the message chain (the 10 s settings and 75 s
// translate budgets) is hosted *inside* the background service worker. If
// Safari fails to revive a suspended/wedged worker, those watchdogs die with
// it and a bare runtime.sendMessage never settles — the popup used to sit on
// "Translating…" forever with no error possible. Racing a local deadline
// surfaces that as an actionable error instead. 15 s comfortably exceeds the
// longest legitimate background path (a 10 s native-settings timeout plus
// content-script ping and injection overhead), so it only fires when the
// worker is genuinely unreachable.
const POPUP_ACTION_TIMEOUT_MS = 15_000;
const workerUnreachableMessage =
  "Safari can't reach the Polylens extension. Quit Safari completely and reopen it.";

function sendMessageWithTimeout(message) {
  return Promise.race([
    browser.runtime.sendMessage(message),
    new Promise((_, reject) => {
      setTimeout(() => {
        reject(new Error(workerUnreachableMessage));
      }, POPUP_ACTION_TIMEOUT_MS);
    })
  ]);
}

const defaultTranslateLabel = "Translate Page";
let busyState = false;
let busyLabel = "";
let busyAction = "translate";
// Null until settings arrive. The native round trip can take seconds on a cold
// start, and acting on the markup's placeholder values would *save* them (the
// first <option>, Bulgarian, used to overwrite the user's language that way). So
// every control stays disabled until then, except the translate button: it takes
// the tap and starts once everything has loaded (see startTranslationFromPopup).
let lastSettings = null;
let settingsFailed = false;
let activeTabTranslationState = null;

// iPadOS Safari reports a desktop platform ("MacIntel") with touch support.
function isIPadPopup() {
  return /iPad/.test(navigator.platform) ||
    (navigator.platform === "MacIntel" && navigator.maxTouchPoints > 1);
}

// Only iPhone/iPod get the full-screen sheet layout. iPad is deliberately
// excluded: its popup is a *popover* that Safari sizes from the document's
// natural height (like macOS). The sheet layout's 100vh sizing collapses it —
// the popover opens small, 100vh equals that small viewport, the document
// never outgrows it, and the content ends up scrolling inside a shrunken box.
function isIOSPopup() {
  return /iP(?:hone|od)/.test(navigator.platform);
}

const iosPopup = isIOSPopup();
document.body.classList.toggle("ios-popup", iosPopup);
document.body.classList.toggle("ipad-popup", isIPadPopup());

// Clear a failure badge set by the keyboard-command path — opening the popup
// means the user is looking at the real UI now.
try {
  browser.action?.setBadgeText?.({ text: "" });
} catch {
  // Best-effort.
}

function hasRestorableTranslation() {
  const state = activeTabTranslationState;
  if (!state) return false;
  if (state.translating || state.translatedCount > 0 || state.pendingCount > 0) {
    return true;
  }
  // Running, with nothing translated yet. A pass that failed or paused before
  // changing the page leaves nothing to restore, so offer Translate instead.
  // (iOS pauses the page while this popup covers it; that doesn't count.)
  return Boolean(state.enabled && !state.failed && (!state.paused || state.pausedByDismissal));
}

function primaryAction() {
  return hasRestorableTranslation() ? "restore" : "translate";
}

// Nothing can be changed while settings load or an action runs.
function controlsUnavailable() {
  return busyState || lastSettings === null;
}

// Language and scope additionally lock while the page is translated, so one page
// can't end up half in each. The model doesn't: every request reads the active
// model afresh, and "try a different model" is what a failed pass asks for.
function pageControlsLocked() {
  return controlsUnavailable() || hasRestorableTranslation();
}

function providerLabelFromRaw(provider) {
  switch (provider) {
    case "gemini": return "Google";
    case "openrouter": return "OpenRouter";
    case "groq": return "Groq";
    case "chatgpt": return "ChatGPT";
    default: return "OpenAI";
  }
}

function readyModels(settings) {
  if (!settings || !Array.isArray(settings.savedModels)) return [];
  return settings.savedModels.filter((model) => model && model.ready);
}

function effectiveActiveModel(settings) {
  const ready = readyModels(settings);
  if (ready.length === 0) return null;
  return ready.find((model) => model.id === settings?.activeModelID) || ready[0];
}

function selectedLanguageLabel() {
  const option = targetLanguage.selectedOptions?.[0];
  return option?.textContent?.trim() || "English (American)";
}

function compactLanguageLabel(label) {
  return label
    .replace("English (American)", "English (US)")
    .replace("English (British)", "English (UK)")
    .replace("Portuguese (Brazilian)", "Portuguese (BR)")
    .replace("Portuguese (European)", "Portuguese (EU)");
}

function formatNumber(value) {
  return Math.max(0, Number(value) || 0).toLocaleString();
}

// The active page's own count. (The native `lastUsage` is whichever page
// translated last, which made a fresh page open with someone else's total.)
function renderUsage() {
  if (lastSettings === null) {
    usageState.textContent = "–";
    return;
  }
  const total = Math.max(0, Number(activeTabTranslationState?.usage?.totalTokens) || 0);
  const cap = Math.max(0, Number(lastSettings.sessionTokenLimit) || 0);
  usageState.textContent = cap > 0
    ? `${formatNumber(total)} / ${formatNumber(cap)}`
    : `${formatNumber(total)} tokens`;

  if (usageMeter) {
    const rawRatio = cap > 0 ? total / cap : 0;
    const percent = Math.max(0, Math.min(100, rawRatio * 100));
    usageMeter.style.setProperty("--progress", `${percent.toFixed(2)}%`);
  }
}

function setPrimaryPresentation(action, label) {
  translateButton.classList.toggle("restore", action === "restore");
  primaryIcon.innerHTML = action === "restore" ? restoreIcon : translateIcon;
  primaryLabel.textContent = label;
}

function renderSelectedSummaries() {
  if (chatGPTPlanHint) {
    chatGPTPlanHint.hidden = effectiveActiveModel(lastSettings)?.provider !== "chatgpt";
  }
  if (lastSettings === null) {
    const placeholder = settingsFailed ? "Unavailable" : "Loading…";
    languageDisplay.textContent = placeholder;
    modelProviderDisplay.textContent = placeholder;
    modelDisplay.textContent = "";
    return;
  }

  const active = effectiveActiveModel(lastSettings);
  const language = selectedLanguageLabel();
  languageDisplay.textContent = compactLanguageLabel(language);

  if (active) {
    const provider = active.providerLabel || providerLabelFromRaw(active.provider);
    modelProviderDisplay.textContent = provider;
    modelDisplay.textContent = active.modelId || "Model";
  } else {
    modelProviderDisplay.textContent = "No model";
    modelDisplay.textContent = "Add one in the Polylens app";
  }
}

function renderHeroAndPrimary() {
  const action = busyState ? busyAction : primaryAction();
  const active = effectiveActiveModel(lastSettings);
  const configured = active !== null;
  const activeTranslation = hasRestorableTranslation();
  const pageLocked = pageControlsLocked();
  const modelLocked = controlsUnavailable();

  document.body.classList.toggle("translation-active", activeTranslation);
  targetLanguage.disabled = pageLocked;
  languageField?.classList.toggle("locked", pageLocked);
  if (modelSelect && configured) {
    modelSelect.disabled = modelLocked;
  }
  modelField?.classList.toggle("locked", modelLocked);
  if (lockedHint) {
    lockedHint.hidden = !activeTranslation || controlsUnavailable();
  }

  if (busyState) {
    setPrimaryPresentation(action, busyLabel || (action === "restore" ? "Restoring..." : "Translating..."));
    translateButton.disabled = true;
    translateButton.title = "";
    return;
  }

  if (action === "restore") {
    setPrimaryPresentation("restore", "Restore Original");
    translateButton.disabled = false;
    translateButton.title = "";
    return;
  }

  if (lastSettings === null) {
    setPrimaryPresentation("translate", defaultTranslateLabel);
    translateButton.disabled = settingsFailed;
    translateButton.title = "";
    return;
  }

  if (!configured) {
    setPrimaryPresentation("translate", defaultTranslateLabel);
    translateButton.disabled = true;
    translateButton.title = "Open the app to add a model";
    return;
  }

  setPrimaryPresentation(
    "translate",
    activeTabTranslationState?.failed ? "Try Again" : defaultTranslateLabel
  );
  translateButton.disabled = false;
  translateButton.title = "";
}

function updateControls() {
  renderSelectedSummaries();
  renderHeroAndPrimary();
  renderScopeToggle();
  renderUsage();
}

function renderModelOptions(settings) {
  if (!modelSelect) return;
  const ready = readyModels(settings);
  modelSelect.replaceChildren();

  if (ready.length === 0) {
    const option = document.createElement("option");
    option.value = "";
    option.textContent = "Add a model in the Polylens app";
    modelSelect.append(option);
    modelSelect.disabled = true;
    modelField?.classList.add("error");
    return;
  }

  modelField?.classList.remove("error");
  modelSelect.disabled = controlsUnavailable();
  const active = effectiveActiveModel(settings);
  for (const model of ready) {
    const option = document.createElement("option");
    option.value = model.id;
    const label = model.providerLabel || providerLabelFromRaw(model.provider);
    option.textContent = `${model.modelId} (${label})`;
    if (active && model.id === active.id) option.selected = true;
    modelSelect.append(option);
  }
}

function renderScopeToggle() {
  if (!articleDetectionToggle || !articleModeButton || !visibleModeButton) return;
  const articleMode = Boolean(articleDetectionToggle.checked);
  const controlsLocked = pageControlsLocked();
  articleModeButton.classList.toggle("selected", articleMode);
  visibleModeButton.classList.toggle("selected", !articleMode);
  articleModeButton.setAttribute("aria-pressed", String(articleMode));
  visibleModeButton.setAttribute("aria-pressed", String(!articleMode));
  articleModeButton.disabled = controlsLocked;
  visibleModeButton.disabled = controlsLocked;
  articleDetectionToggle.disabled = controlsLocked;
  articleDetectionRow?.classList.toggle("article-mode", articleMode);
  articleDetectionRow?.classList.toggle("locked", controlsLocked);
}

function setBusy(isBusy, label = "Translating...", action = primaryAction()) {
  busyState = isBusy;
  busyLabel = isBusy ? label : "";
  busyAction = action;
  updateControls();
}

function closePopupAfterStart() {
  setTimeout(() => {
    window.close();
  }, 0);
}

function renderBuildFooter(native) {
  const manifest = browser.runtime.getManifest?.() || {};
  const stamp = (globalThis.POLYLENS_BUILD || {});
  const extParts = [`Ext ${manifest.version || "?"}`];
  if (stamp.sha) extParts.push(stamp.sha);
  buildExtension.textContent = extParts.join(" · ");

  const n = native || {};
  const nativeParts = [];
  if (n.shortVersion || n.bundleVersion) {
    const ver = n.shortVersion || "?";
    const build = n.bundleVersion ? ` (${n.bundleVersion})` : "";
    nativeParts.push(`App ${ver}${build}`);
  } else {
    nativeParts.push("App ?");
  }
  if (n.sha) nativeParts.push(n.sha);
  buildNative.textContent = nativeParts.join(" · ");
}

function renderStaleBanner(settings) {
  if (!staleBanner) return;
  if (!settings?.staleExtension) {
    staleBanner.hidden = true;
    staleBanner.textContent = "";
    return;
  }
  const host = settings.hostApp || {};
  const expected = host.shortVersion
    ? `${host.shortVersion}${host.bundleVersion ? ` (${host.bundleVersion})` : ""}`
    : (host.sha || "the latest install");
  staleBanner.replaceChildren();
  const title = document.createElement("strong");
  title.textContent = "Extension is out of date";
  const body = document.createElement("span");
  body.textContent = `The Polylens app on this device is ${expected}, but Safari is still running an older extension bundle. Quit Safari from the app switcher and reopen it to load the latest.`;
  staleBanner.append(title, body);
  staleBanner.hidden = false;
}

async function loadSettings() {
  const settings = await sendMessageWithTimeout({ type: "getSettings" });
  if (!settings || settings.ok === false) {
    throw new Error(settings?.error?.message || workerUnreachableMessage);
  }
  lastSettings = settings;
  targetLanguage.value = settings.targetLanguage || "EN-US";
  renderBuildFooter(settings.native);
  renderStaleBanner(settings);

  const active = effectiveActiveModel(settings);
  if (active && settings.activeModelID !== active.id) {
    saveQuickSettings({ activeModelID: active.id }).catch((error) => {
      console.warn(error?.message || "Unable to persist active model");
    });
    settings.activeModelID = active.id;
  }

  renderModelOptions(settings);
  updateControls();
}

async function loadArticleDetectionToggle() {
  try {
    const state = await sendMessageWithTimeout({ type: "getActiveTabArticleDetection" });
    if (state?.available) {
      articleDetectionToggle.checked = Boolean(state.enabled);
      renderScopeToggle();
      return;
    }
  } catch (error) {
    console.warn(error?.message || "Unable to load article-detection state");
  }
  if (lastSettings && typeof lastSettings.articleDetectionEnabled === "boolean") {
    articleDetectionToggle.checked = lastSettings.articleDetectionEnabled;
  } else {
    articleDetectionToggle.checked = true;
  }
  renderScopeToggle();
}

async function loadActiveTabTranslationState() {
  try {
    const state = await sendMessageWithTimeout({ type: "getActiveTabTranslationState" });
    activeTabTranslationState = state?.available === false ? null : state;
  } catch {
    activeTabTranslationState = null;
  }
  updateControls();
}

async function saveQuickSettings(overrides = {}) {
  const response = await sendMessageWithTimeout({
    type: "saveSettings",
    settings: {
      targetLanguage: targetLanguage.value,
      ...overrides
    }
  });
  if (response?.ok === false) {
    throw new Error(response.error?.message || "Unable to save settings");
  }
}

async function startTranslationFromPopup() {
  setBusy(true, "Translating...", "translate");
  clearError();
  let failureMessage = "";
  try {
    // A tap on a disabled button would just vanish, so an early one waits here.
    await popupLoaded;
    // Loading may have shown that there is nothing to start: it failed (and says
    // so), no model is set up, or the page is already translated.
    if (effectiveActiveModel(lastSettings) === null || hasRestorableTranslation()) {
      return;
    }
    await saveQuickSettings();
    const response = await sendMessageWithTimeout({
      type: "startTranslateActiveTab",
      articleDetectionEnabled: articleDetectionToggle.checked
    });
    if (response?.state) {
      activeTabTranslationState = response.state;
    }
    closePopupAfterStart();
    return;
  } catch (error) {
    failureMessage = error?.message || "Translation failed";
    console.warn(failureMessage);
  } finally {
    setBusy(false);
    if (failureMessage) {
      translateButton.title = failureMessage;
      showError(failureMessage);
    }
  }
}

async function restoreActiveTabFromPopup() {
  setBusy(true, "Restoring...", "restore");
  clearError();
  let failureMessage = "";
  try {
    await sendMessageWithTimeout({ type: "restoreActiveTab" });
    await loadActiveTabTranslationState();
  } catch (error) {
    failureMessage = error?.message || "Unable to restore original text";
    console.warn(failureMessage);
  } finally {
    setBusy(false);
    if (failureMessage) {
      translateButton.title = failureMessage;
      showError(failureMessage);
    } else {
      translateButton.title = "";
    }
  }
}

translateButton.addEventListener("click", async () => {
  if (primaryAction() === "restore") {
    await restoreActiveTabFromPopup();
  } else {
    await startTranslationFromPopup();
  }
});

targetLanguage.addEventListener("change", async () => {
  if (pageControlsLocked()) return;
  lastSettings.targetLanguage = targetLanguage.value;
  updateControls();
  try {
    await saveQuickSettings();
  } catch (error) {
    console.warn(error?.message || "Unable to save settings");
    showError(error?.message || "Unable to save the language.");
  }
});

// A plain link would navigate inside the popup.
chatGPTUsageLink?.addEventListener("click", (event) => {
  event.preventDefault();
  browser.tabs.create({ url: chatGPTUsageLink.href });
  window.close();
});

modelSelect.addEventListener("change", async () => {
  if (controlsUnavailable()) return;
  if (!modelSelect.value) return;
  lastSettings.activeModelID = modelSelect.value;
  updateControls();
  try {
    await saveQuickSettings({ activeModelID: modelSelect.value });
  } catch (error) {
    console.warn(error?.message || "Unable to save model selection");
    showError(error?.message || "Unable to save the model.");
  }
});

async function persistArticleDetection(enabled) {
  if (pageControlsLocked()) return;
  articleDetectionToggle.checked = enabled;
  renderScopeToggle();
  try {
    await sendMessageWithTimeout({
      type: "setActiveTabArticleDetection",
      enabled: articleDetectionToggle.checked
    });
  } catch (error) {
    console.warn(error?.message || "Unable to update article detection for this tab");
  }
}

articleModeButton.addEventListener("click", () => {
  persistArticleDetection(true);
});

visibleModeButton.addEventListener("click", () => {
  persistArticleDetection(false);
});

articleDetectionToggle.addEventListener("change", () => {
  persistArticleDetection(articleDetectionToggle.checked);
});

const popupLoaded = Promise.all([
  loadSettings().catch((error) => {
    // The controls stay disabled; say why, so the user knows to restart Safari.
    settingsFailed = true;
    updateControls();
    console.warn(error?.message || "Unable to load settings");
    showError(error?.message || "Unable to load settings");
  }),
  loadArticleDetectionToggle(),
  loadActiveTabTranslationState()
]);
updateControls();
renderConcurrencyToggle();
