// Tapping Translate Page while the popup is still loading: runs the real
// popup.js over fake elements, with the background's answers held back.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const source = fs.readFileSync(path.join(__dirname, "..", "..", "WebExtension", "popup.js"), "utf8");

class FakeElement {
  constructor() {
    this.listeners = {};
    this.dataset = {};
    this.style = { setProperty() {} };
    this.classList = { toggle() {}, add() {}, remove() {} };
    this.disabled = false;
    this.hidden = false;
    this.textContent = "";
  }

  addEventListener(type, listener) {
    this.listeners[type] = listener;
  }

  // Like a browser: a disabled button gets no click.
  tap() {
    return this.disabled ? undefined : this.listeners.click?.({ preventDefault() {} });
  }

  closest() {
    return new FakeElement();
  }

  setAttribute() {}
  append() {}
  replaceChildren() {}
}

const settle = () => new Promise((resolve) => setImmediate(resolve));

function openPopup() {
  const elements = new Map();
  const element = (id) => {
    if (!elements.has(id)) {
      elements.set(id, new FakeElement());
    }
    return elements.get(id);
  };
  element("translateButton").disabled = true; // as in popup.html
  element("targetLanguage").value = "BG"; // the markup's first <option>
  element("articleDetectionToggle").checked = true;

  const sent = [];
  const waiting = new Map();
  const context = {
    console: { warn() {} },
    navigator: { platform: "iPhone", maxTouchPoints: 5 },
    document: {
      body: new FakeElement(),
      getElementById: element,
      createElement: () => new FakeElement()
    },
    window: { close() {} },
    // The deadlines must not keep the test process alive.
    setTimeout: (callback, ms) => setTimeout(callback, ms).unref(),
    browser: {
      action: { setBadgeText() {} },
      storage: { local: { get: async () => ({}) } },
      runtime: {
        getManifest: () => ({ version: "0" }),
        sendMessage(message) {
          sent.push(message);
          if (message.type === "saveSettings") {
            return Promise.resolve({ ok: true });
          }
          if (message.type === "startTranslateActiveTab") {
            return Promise.resolve({ accepted: true, state: { enabled: true } });
          }
          return new Promise((resolve) => waiting.set(message.type, resolve));
        }
      }
    }
  };
  vm.runInNewContext(source, context);

  return {
    button: element("translateButton"),
    label: element("primaryLabel"),
    error: element("errorMessage"),
    types: () => sent.map(({ type }) => type),
    sent,
    async answer({ settings = readySettings, scope = false, state = { available: false } } = {}) {
      waiting.get("getSettings")(settings);
      await settle();
      waiting.get("getActiveTabArticleDetection")({ available: true, enabled: scope });
      waiting.get("getActiveTabTranslationState")(state);
      await settle();
    }
  };
}

const model = { id: "openai:m", provider: "openai", modelId: "m", ready: true };
const readySettings = { targetLanguage: "FI", savedModels: [model], activeModelID: model.id };

test("a tap while the popup loads starts once, with the loaded settings", async () => {
  const popup = openPopup();
  assert.equal(popup.button.disabled, false);

  popup.button.tap();
  assert.equal(popup.label.textContent, "Translating...");
  popup.button.tap();
  await settle();
  assert.ok(!popup.types().includes("saveSettings"), "nothing may be saved before the settings are known");

  await popup.answer({ scope: false });

  const saved = popup.sent.filter(({ type }) => type === "saveSettings");
  assert.deepEqual(saved.map(({ settings }) => settings.targetLanguage), ["FI"]);
  const starts = popup.sent.filter(({ type }) => type === "startTranslateActiveTab");
  assert.deepEqual(starts.map(({ articleDetectionEnabled }) => articleDetectionEnabled), [false]);
});

test("an early tap doesn't restart or restore a page that is already translated", async () => {
  const popup = openPopup();
  popup.button.tap();
  await popup.answer({ state: { enabled: true, translatedCount: 3 } });

  assert.ok(!popup.types().includes("startTranslateActiveTab"));
  assert.ok(!popup.types().includes("restoreActiveTab"));
  assert.equal(popup.label.textContent, "Restore Original");
  assert.equal(popup.button.disabled, false);
});

test("an early tap ends in a disabled button when no model is set up", async () => {
  const popup = openPopup();
  popup.button.tap();
  await popup.answer({ settings: { targetLanguage: "FI", savedModels: [] } });

  assert.ok(!popup.types().includes("saveSettings"));
  assert.ok(!popup.types().includes("startTranslateActiveTab"));
  assert.equal(popup.button.disabled, true);
});

test("an early tap keeps the error when the settings can't be loaded", async () => {
  const popup = openPopup();
  popup.button.tap();
  await popup.answer({ settings: { ok: false, error: { message: "Quit Safari" } } });

  assert.ok(!popup.types().includes("saveSettings"));
  assert.ok(!popup.types().includes("startTranslateActiveTab"));
  assert.equal(popup.button.disabled, true);
  assert.equal(popup.error.textContent, "Quit Safari");
  assert.equal(popup.error.hidden, false);
});
