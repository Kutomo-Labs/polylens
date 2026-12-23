const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

class FakeClassList {
  add() {}
  remove() {}
  toggle() {}
}

class FakeElement {
  constructor(tagName, attributes = {}) {
    this.nodeType = 1;
    this.tagName = tagName.toUpperCase();
    this.attributes = { ...attributes };
    this.childNodes = [];
    this.parentElement = null;
    this.parentNode = null;
    this.previousSibling = null;
    this.nextSibling = null;
    this.style = {};
    this.dataset = {};
    this.hidden = false;
    this.isConnected = false;
    this.shadowRoot = null;
    this.classList = new FakeClassList();
    this.id = attributes.id || "";
    this.className = attributes.class || "";
  }

  appendChild(child) {
    const previous = this.childNodes[this.childNodes.length - 1] || null;
    if (previous) {
      previous.nextSibling = child;
    }
    child.previousSibling = previous;
    child.nextSibling = null;
    child.parentElement = this;
    child.parentNode = this;
    this.childNodes.push(child);
    return child;
  }

  append(...children) {
    for (const child of children) {
      this.appendChild(child);
    }
  }

  attachShadow() {
    this.shadowRoot = new FakeShadowRoot();
    return this.shadowRoot;
  }

  addEventListener() {}

  setAttribute(name, value) {
    this.attributes[name] = String(value);
    if (name === "id") this.id = String(value);
    if (name === "class") this.className = String(value);
  }

  getAttribute(name) {
    return this.attributes[name] ?? null;
  }

  get textContent() {
    return this.childNodes.map((child) => child.textContent).join("");
  }

  set textContent(value) {
    this.childNodes = [text(value)];
    this.childNodes[0].parentElement = this;
    this.childNodes[0].parentNode = this;
  }

  matches(selector) {
    return selector.split(",").some((part) => this.matchesSingle(part.trim()));
  }

  matchesSingle(selector) {
    if (!selector) return false;
    const lowerTag = this.tagName.toLowerCase();
    if (/^[a-z][a-z0-9-]*$/i.test(selector)) {
      return lowerTag === selector.toLowerCase();
    }
    if (selector === "[contenteditable]") {
      return Object.prototype.hasOwnProperty.call(this.attributes, "contenteditable");
    }
    const attrMatch = selector.match(/^\[([^=\]]+)(?:=['"]?([^'"\]]+)['"]?)?\]$/);
    if (!attrMatch) return false;
    const [, name, expected] = attrMatch;
    if (!Object.prototype.hasOwnProperty.call(this.attributes, name)) {
      return false;
    }
    return expected === undefined || this.attributes[name] === expected;
  }

  closest(selector) {
    let element = this;
    while (element) {
      if (element.matches(selector)) {
        return element;
      }
      element = element.parentElement;
    }
    return null;
  }

  querySelector(selector) {
    return this.querySelectorAll(selector)[0] || null;
  }

  querySelectorAll(selector) {
    const results = [];
    const visit = (node) => {
      if (node.nodeType === 1 && node.matches(selector)) {
        results.push(node);
      }
      for (const child of node.childNodes || []) {
        visit(child);
      }
    };
    for (const child of this.childNodes) {
      visit(child);
    }
    return results;
  }

  getRootNode() {
    return fakeDocument;
  }
}

class FakeShadowRoot extends FakeElement {
  constructor() {
    super("#shadow-root");
  }

  set innerHTML(_value) {}
}

class FakeText {
  constructor(value) {
    this.nodeType = 3;
    this.nodeValue = value;
    this.parentElement = null;
    this.parentNode = null;
    this.previousSibling = null;
    this.nextSibling = null;
    this.isConnected = false;
  }

  get textContent() {
    return this.nodeValue;
  }

  set textContent(value) {
    this.nodeValue = value;
  }

  getRootNode() {
    return fakeDocument;
  }
}

function element(tagName, ...children) {
  const el = new FakeElement(tagName);
  el.append(...children);
  return el;
}

function text(value) {
  return new FakeText(value);
}

const fakeDocument = {
  readyState: "complete",
  hidden: false,
  visibilityState: "visible",
  head: new FakeElement("head"),
  body: new FakeElement("body"),
  documentElement: new FakeElement("html"),
  addEventListener() {},
  createElement(tagName) {
    return new FakeElement(tagName);
  },
  createRange() {
    return {
      detach() {},
      getClientRects() {
        return [{ width: 100, height: 20, top: 0, left: 0, right: 100, bottom: 20 }];
      },
      selectNodeContents() {}
    };
  },
  createTreeWalker() {
    return { nextNode: () => null };
  },
  getElementById() {
    return null;
  },
  querySelectorAll() {
    return [];
  }
};
fakeDocument.documentElement.append(fakeDocument.head, fakeDocument.body);

function loadContentHooks({ sendMessage } = {}) {
  const listeners = [];
  const context = {
    TextEncoder,
    browser: {
      runtime: {
        onMessage: {
          addListener(listener) {
            listeners.push(listener);
          }
        },
        sendMessage: sendMessage || (async () => ({ ok: true }))
      }
    },
    clearInterval,
    clearTimeout,
    console: { warn() {} },
    document: fakeDocument,
    getComputedStyle: () => ({ display: "block", opacity: "1", visibility: "visible" }),
    globalThis: null,
    location: { href: "https://example.test/" },
    matchMedia: () => ({ matches: true }),
    MutationObserver: class {
      observe() {}
    },
    Node: { ELEMENT_NODE: 1, TEXT_NODE: 3 },
    NodeFilter: { FILTER_ACCEPT: 1, FILTER_REJECT: 2, SHOW_TEXT: 4 },
    requestAnimationFrame(callback) {
      callback();
    },
    setInterval,
    setTimeout,
    window: {
      addEventListener() {},
      innerHeight: 768,
      innerWidth: 1024
    },
    __POLYLENS_ENABLE_TEST_HOOKS__: true
  };
  context.globalThis = context;

  const source = fs.readFileSync(path.join(__dirname, "..", "..", "WebExtension", "content.js"), "utf8");
  vm.runInNewContext(source, context, { filename: "WebExtension/content.js" });

  return { hooks: context.__POLYLENS_TEST_HOOKS__, listeners };
}

test("block segments preserve a styled lead-in and write the remaining translation to the body node", () => {
  const { hooks } = loadContentHooks();
  const lead = text("MAKSUTTOMALLA");
  const body = text(" opetuksella on pyritty vahvistamaan tasa-arvoa.");
  element("p", element("strong", lead), body);

  const source = hooks.buildBlockSegment([lead, body]);
  assert.equal(source.text, "MAKSUTTOMALLA opetuksella on pyritty vahvistamaan tasa-arvoa.");

  hooks.applySource(source, "Free education has aimed to strengthen equality.");

  assert.equal(lead.nodeValue, "Free");
  assert.equal(body.nodeValue, " education has aimed to strengthen equality.");
  assert.equal(hooks.testState.isTranslatedNode(lead), true);
  assert.equal(hooks.testState.isTranslatedNode(body), true);
});

test("template segments keep inline link text while translating surrounding text", () => {
  const { hooks } = loadContentHooks();
  const before = text("Puheenjohtaja ");
  const linkText = text("Mirva Saukkola");
  const after = text(" sanoi esityksen menneen lapi.");
  const link = element("a", linkText);
  const block = element("p", before, link, after);

  const source = hooks.buildTemplateSegment({ block, nodes: [before, linkText, after] });
  assert.equal(source.text, "Puheenjohtaja Mirva Saukkola sanoi esityksen menneen lapi.");
  assert.equal(hooks.segmentNodeIds(source).length, 2);

  hooks.applySource(source, "Chair Mirva Saukkola said the proposal passed.");

  assert.equal(before.nodeValue, "Chair ");
  assert.equal(linkText.nodeValue, "Mirva Saukkola");
  assert.equal(after.nodeValue, " said the proposal passed.");
  assert.equal(hooks.testState.isTranslatedNode(linkText), true);
});

test("template fallback flattens safely when a translated atom cannot be anchored", () => {
  const { hooks } = loadContentHooks();
  const before = text("According to ");
  const linkText = text("Mirva Saukkola");
  const after = text(", the proposal passed.");
  const link = element("a", linkText);
  const block = element("p", before, link, after);

  const source = hooks.buildTemplateSegment({ block, nodes: [before, linkText, after] });
  hooks.applySource(source, "The chair said the proposal passed.");

  assert.equal(before.nodeValue, "");
  assert.equal(linkText.nodeValue, "");
  assert.equal(after.nodeValue, "The chair said the proposal passed.");
});

test("restoreOriginals puts translated member nodes back to their original text", () => {
  const { hooks } = loadContentHooks();
  const first = text("This is ");
  const emphasized = text("important");
  const last = text(" news.");
  element("p", first, element("strong", emphasized), last);

  const source = hooks.buildBlockSegment([first, emphasized, last]);
  hooks.applySource(source, "Tama on tarkea uutinen.");
  assert.equal(first.nodeValue + emphasized.nodeValue + last.nodeValue, "Tama on tarkea uutinen.");

  assert.equal(hooks.restoreOriginals().restored, true);

  assert.equal(first.nodeValue, "This is ");
  assert.equal(emphasized.nodeValue, "important");
  assert.equal(last.nodeValue, " news.");
  assert.equal(hooks.testState.isTranslatedNode(first), false);
});

test("chunkSegments respects the native batch count and byte-size limits", () => {
  const { hooks } = loadContentHooks();
  const countLimited = Array.from({ length: 36 }, (_, index) => ({
    id: `seg-${index}`,
    text: "short"
  }));

  // The first chunk is capped at 5 for fast first paint; the rest use the
  // native 25-segment limit.
  assert.deepEqual(Array.from(hooks.chunkSegments(countLimited), (chunk) => chunk.length), [5, 25, 6]);

  const byteLimited = [
    { id: "large-1", text: "x".repeat(40 * 1024) },
    { id: "large-2", text: "y".repeat(40 * 1024) }
  ];

  assert.deepEqual(Array.from(hooks.chunkSegments(byteLimited), (chunk) => chunk.length), [1, 1]);
});

test("chunkSegments keeps a small pass in a single chunk", () => {
  const { hooks } = loadContentHooks();
  const few = Array.from({ length: 5 }, (_, index) => ({ id: `seg-${index}`, text: "short" }));
  assert.deepEqual(Array.from(hooks.chunkSegments(few), (chunk) => chunk.length), [5]);
});

test("runWithConcurrency keeps at most the requested number of chunks in flight", async () => {
  const { hooks } = loadContentHooks();
  const items = ["a", "b", "c", "d", "e"];
  const completed = [];
  let inFlight = 0;
  let maxInFlight = 0;

  await hooks.runWithConcurrency(items, 2, () => true, async (item) => {
    inFlight += 1;
    maxInFlight = Math.max(maxInFlight, inFlight);
    await new Promise((resolve) => setImmediate(resolve));
    inFlight -= 1;
    completed.push(item);
  });

  assert.equal(maxInFlight, 2);
  assert.deepEqual(completed.sort(), ["a", "b", "c", "d", "e"]);
});

test("runWithConcurrency stops claiming after a failure and rethrows it", async () => {
  const { hooks } = loadContentHooks();
  const items = ["a", "b", "c", "d", "e"];
  const started = [];

  await assert.rejects(
    hooks.runWithConcurrency(items, 1, () => true, async (item) => {
      started.push(item);
      if (item === "b") {
        throw new Error("boom");
      }
    }),
    /boom/
  );

  assert.deepEqual(started, ["a", "b"]);
});

test("template anchors tolerate case and NBSP differences in the echoed name", () => {
  const { hooks } = loadContentHooks();
  const before = text("Puheenjohtaja ");
  const linkText = text("Mirva Saukkola");
  const after = text(" sanoi esityksen menneen lapi.");
  const link = element("a", linkText);
  const block = element("p", before, link, after);

  const source = hooks.buildTemplateSegment({ block, nodes: [before, linkText, after] });
  // The model echoed the name uppercased and with an NBSP — previously this
  // missed the exact-match anchor and forced the flatten fallback.
  hooks.applySource(source, "Chair MIRVA Saukkola said the proposal passed.");

  assert.equal(before.nodeValue, "Chair ");
  assert.equal(linkText.nodeValue, "Mirva Saukkola");
  assert.equal(after.nodeValue, " said the proposal passed.");
});

test("buildNormalizedIndex maps normalized hits back to raw positions", () => {
  const { hooks } = loadContentHooks();
  const raw = "A  B C";
  const { text: normalized, map } = hooks.buildNormalizedIndex(raw);
  assert.equal(normalized, "a b c");
  assert.equal(map[0], 0);
  assert.equal(map[2], 3);
  assert.equal(map[4], 5);
});

test("languagesMatch compares primary subtags conservatively", () => {
  const { hooks } = loadContentHooks();
  assert.equal(hooks.languagesMatch("en", "EN-US"), true);
  assert.equal(hooks.languagesMatch("en-GB", "EN-US"), true);
  assert.equal(hooks.languagesMatch("fi-FI", "FI"), true);
  assert.equal(hooks.languagesMatch("fi", "EN-US"), false);
  assert.equal(hooks.languagesMatch("", "EN-US"), false);
  assert.equal(hooks.languagesMatch(undefined, "EN-US"), false);
});

test("runWithConcurrency stops claiming when shouldContinue turns false", async () => {
  const { hooks } = loadContentHooks();
  const items = ["a", "b", "c", "d"];
  const started = [];
  let go = true;

  await hooks.runWithConcurrency(items, 1, () => go, async (item) => {
    started.push(item);
    if (item === "b") {
      go = false;
    }
  });

  assert.deepEqual(started, ["a", "b"]);
});

test("sendMessageWithDeadline rejects as workerUnreachable when the worker never answers", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { hooks } = loadContentHooks({ sendMessage: () => new Promise(() => {}) });

  const pending = hooks.sendMessageWithDeadline({ type: "translateBatch" }, 80_000);
  const rejection = assert.rejects(pending, (error) => {
    assert.equal(error.code, "workerUnreachable");
    assert.match(error.message, /Quit Safari/);
    return true;
  });

  t.mock.timers.tick(80_000);
  await rejection;
});

test("sendMessageWithDeadline passes a timely response through", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { hooks } = loadContentHooks({ sendMessage: async () => ({ ok: true, marker: 7 }) });

  const response = await hooks.sendMessageWithDeadline({ type: "translateBatch" }, 80_000);
  assert.deepEqual(response, { ok: true, marker: 7 });
});

test("ensurePersistedCacheLoaded resolves at its deadline when the worker never answers", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { hooks } = loadContentHooks({ sendMessage: () => new Promise(() => {}) });

  let settled = false;
  const load = hooks.ensurePersistedCacheLoaded().then(() => {
    settled = true;
  });

  t.mock.timers.tick(4_999);
  await Promise.resolve();
  assert.equal(settled, false);

  t.mock.timers.tick(1);
  await load;
  assert.equal(settled, true);
});
