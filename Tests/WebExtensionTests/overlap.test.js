// Overlapping translation passes: drives the real translateVisible loop through
// the content script's message listener, over a small fake DOM.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const source = fs.readFileSync(path.join(__dirname, "..", "..", "WebExtension", "content.js"), "utf8");

class FakeNode {
  constructor() {
    this.parentElement = null;
    this.previousSibling = null;
  }

  get isConnected() {
    return this.tagName === "HTML" || Boolean(this.parentElement?.isConnected);
  }

  getRootNode() {
    return this.parentElement ? this.parentElement.getRootNode() : this;
  }

  // Only answers "preceding or following?", for nodes in the same tree.
  compareDocumentPosition(other) {
    const order = [];
    const visit = (node) => {
      order.push(node);
      node.childNodes?.forEach(visit);
    };
    visit(this.getRootNode());
    return order.indexOf(other) > order.indexOf(this) ? 4 : 2;
  }
}

class FakeText extends FakeNode {
  constructor(value) {
    super();
    this.nodeType = 3;
    this.nodeValue = value;
  }

  get textContent() {
    return this.nodeValue;
  }
}

class FakeElement extends FakeNode {
  constructor(tagName, ...children) {
    super();
    this.nodeType = 1;
    this.tagName = tagName.toUpperCase();
    this.childNodes = [];
    this.style = {};
    this.dataset = {};
    this.hidden = false;
    this.shadowRoot = null;
    this.listeners = {};
    this.classList = { add() {}, remove() {}, toggle() {} };
    children.forEach((child) => this.appendChild(child));
  }

  appendChild(child) {
    child.previousSibling = this.childNodes.at(-1) || null;
    child.parentElement = this;
    this.childNodes.push(child);
    return child;
  }

  replaceWith(other) {
    const siblings = this.parentElement.childNodes.map((child) => child === this ? other : child);
    const parent = this.parentElement;
    this.parentElement = null;
    parent.childNodes = [];
    siblings.forEach((child) => parent.appendChild(child));
  }

  // Parts of the injected UI (indicator, progress bar) are created on demand,
  // one element per selector.
  attachShadow() {
    const parts = new Map();
    this.shadowRoot = {
      querySelector(selector) {
        if (!parts.has(selector)) parts.set(selector, new FakeElement("div"));
        return parts.get(selector);
      }
    };
    return this.shadowRoot;
  }

  addEventListener(type, listener) {
    this.listeners[type] = listener;
  }

  setAttribute() {}

  get textContent() {
    return this.childNodes.map((child) => child.textContent).join("");
  }

  set textContent(value) {
    this.childNodes = [];
    this.appendChild(new FakeText(value));
  }

  // Tag names are all these tests need; attribute selectors never match.
  matches(selector) {
    return selector.split(",").some((part) => part.trim().toUpperCase() === this.tagName);
  }

  closest(selector) {
    return this.matches(selector) ? this : this.parentElement?.closest(selector) || null;
  }

  querySelectorAll(selector) {
    return this.childNodes.filter((child) => child.nodeType === 1).flatMap((child) => [
      ...(selector === "*" || child.matches(selector) ? [child] : []),
      ...child.querySelectorAll(selector)
    ]);
  }

  querySelector(selector) {
    return this.querySelectorAll(selector)[0] || null;
  }
}

class FakeHighlight extends Set {}

const p = (...children) => new FakeElement("p", ...children.map((child) =>
  typeof child === "string" ? new FakeText(child) : child));
const link = (value) => new FakeElement("a", new FakeText(value));
const paragraphs = (count) => Array.from({ length: count }, (_, i) => p(`Paragraph number ${i}`));

const settle = async () => {
  for (let i = 0; i < 5; i += 1) {
    await new Promise((resolve) => setImmediate(resolve));
  }
};

// Every translateBatch waits in `requests` until the test answers it. Debounce
// and collapse timers are collected, not run; `fireDebounce` runs a scroll pass.
function openPage(blocks, { cache = {}, holdCacheLoad = false, article = false } = {}) {
  const body = new FakeElement("body", ...blocks);
  const html = new FakeElement("html", new FakeElement("head"), body);
  const documentListeners = {};
  const requests = [];
  const store = { ...cache };
  const timers = new Map();
  const highlights = new Map();
  let nextTimer = 1;
  let listener = null;
  let releaseCacheLoad = () => {};
  let failNextWalk = false;

  const document = {
    readyState: "complete",
    hidden: false,
    visibilityState: "visible",
    title: "Page",
    head: html.childNodes[0],
    body,
    documentElement: html,
    addEventListener: (type, handler) => { documentListeners[type] = handler; },
    createElement: (tagName) => new FakeElement(tagName),
    createRange: () => ({
      detach() {},
      selectNodeContents() {},
      getClientRects: () => [{ width: 10, height: 10, top: 0, left: 0, right: 10, bottom: 10 }]
    }),
    createTreeWalker(root, _show, filter) {
      if (failNextWalk) {
        failNextWalk = false;
        throw new Error("walker failed");
      }
      const all = [];
      const visit = (node) => node.nodeType === 3 ? all.push(node) : node.childNodes?.forEach(visit);
      visit(root === document ? body : root);
      return {
        currentNode: root,
        nextNode() {
          const next = all.slice(all.indexOf(this.currentNode) + 1)
            .find((node) => !filter || filter.acceptNode(node) === 1);
          if (next) this.currentNode = next;
          return next || null;
        },
        previousNode() {
          const previous = all.slice(0, Math.max(all.indexOf(this.currentNode), 0)).reverse()
            .find((node) => !filter || filter.acceptNode(node) === 1);
          if (previous) this.currentNode = previous;
          return previous || null;
        }
      };
    },
    getElementById: () => null,
    cloneNode: () => document,
    querySelectorAll: (selector) => html.querySelectorAll(selector)
  };

  const sendMessage = async (message) => {
    switch (message.type) {
      case "loadTranslationCache":
        if (holdCacheLoad) {
          await new Promise((resolve) => { releaseCacheLoad = resolve; });
        }
        return { ok: true, entries: { ...store } };
      case "storeTranslationCache":
        Object.assign(store, message.entries);
        return { ok: true };
      case "translateBatch":
        return new Promise((resolve, reject) => {
          requests.push({
            lang: message.targetLang,
            texts: Array.from(message.segments, (segment) => segment.text),
            usage: message.cumulativeUsage.totalTokens,
            sessionId: message.sessionId,
            reject,
            respond: (response) => resolve(response),
            answer: (extra = {}) => resolve({
              ok: true,
              usage: { inputTokens: 50, outputTokens: 50, totalTokens: 100 },
              translations: Array.from(message.segments, (segment) => ({
                id: segment.id,
                text: `[${message.targetLang}] ${segment.text}`
              })),
              ...extra
            })
          });
        });
      default:
        return { ok: true };
    }
  };

  const context = {
    TextEncoder,
    CSS: { highlights },
    Highlight: FakeHighlight,
    MutationObserver: class { observe() {} },
    Node: { ELEMENT_NODE: 1, TEXT_NODE: 3, DOCUMENT_POSITION_FOLLOWING: 4 },
    NodeFilter: { FILTER_ACCEPT: 1, FILTER_REJECT: 2, SHOW_TEXT: 4 },
    browser: { runtime: { onMessage: { addListener: (l) => { listener = l; } }, sendMessage } },
    console: { warn() {} },
    document,
    getComputedStyle: () => ({ display: "block", opacity: "1", visibility: "visible" }),
    location: { href: "https://example.test/", hostname: "example.test" },
    matchMedia: () => ({ matches: false }),
    requestAnimationFrame: (callback) => callback(),
    setTimeout: (callback, ms) => {
      timers.set(nextTimer, { callback, ms });
      return nextTimer++;
    },
    clearTimeout: (id) => timers.delete(id),
    setInterval: () => 1,
    clearInterval() {},
    window: { addEventListener() {}, innerHeight: 768, innerWidth: 1024 }
  };
  if (article) {
    context.Readability = class {
      parse() {
        return { title: "", textContent: body.querySelector("article")?.textContent || "" };
      }
    };
  }
  context.globalThis = context;
  vm.runInNewContext(source, context, { filename: "WebExtension/content.js" });

  const injected = (id) => html.childNodes.find((node) => node.id === id);
  const send = (type, extra = {}) => listener({
    type, targetLang: "FI", scrollTranslationEnabled: true, articleDetectionEnabled: article, ...extra
  });

  return {
    requests,
    store,
    send,
    texts: () => blocks.map((block) => block.textContent),
    // The keyboard shortcut's message. Its promise lasts the whole pass.
    start(targetLang = "FI") {
      const result = send("translateVisiblePage", { targetLang });
      result.catch(() => {});
      return result;
    },
    state: () => send("getTranslationState"),
    scroll: () => documentListeners.scroll(),
    async fireDebounce() {
      const due = [...timers].filter(([, timer]) => timer.ms === 450);
      for (const [id, timer] of due) {
        timers.delete(id);
        timer.callback();
      }
      await settle();
      return due.length;
    },
    releaseCacheLoad: () => releaseCacheLoad(),
    failNextWalk: () => { failNextWalk = true; },
    clickCancel: () => injected("__polylensTranslationIndicator").shadowRoot.querySelector(".cancel").listeners.click(),
    clickShowOriginal: () => injected("__polylensTranslationIndicator").shadowRoot.querySelector(".toggle-display").listeners.click(),
    indicator: () => injected("__polylensTranslationIndicator").shadowRoot.querySelector(".text").textContent,
    indicatorHidden: () => injected("__polylensTranslationIndicator").hidden,
    progress: () => injected("__polylensProgressFilament").shadowRoot.querySelector(".fill").style.width,
    pendingHighlightCount: () => [...highlights]
      .filter(([name]) => name.startsWith("polylens-pending"))
      .reduce((sum, [, tier]) => sum + tier.size, 0),
    // Answer requests, including the ones that follow, until none are left.
    async finish(skip = []) {
      const done = new Set(skip);
      for (;;) {
        const request = requests.find((candidate) => !done.has(candidate));
        if (!request) return;
        done.add(request);
        request.answer();
        await settle();
      }
    }
  };
}

const allIn = (page, lang) => page.texts().every((value) => value.startsWith(`[${lang}] Paragraph`));
const miskeyed = (page) => Object.entries(page.store)
  .filter(([key, value]) => !value.startsWith(`[${key.split("\u001f")[0]}]`));

for (const restoreFirst of [true, false]) {
  test(`a restart in another language ${restoreFirst ? "after Restore" : "without Restore"} drops the old pass`, async () => {
    const page = openPage(paragraphs(70));
    const oldPass = page.start("FI");
    await settle();
    assert.equal(page.requests.length, 2);
    // One old chunk lands before the restart, so part of the page is Finnish.
    page.requests[0].answer();
    await settle();
    assert.equal(page.texts()[0], "[FI] Paragraph number 0");
    const old = page.requests.slice();
    assert.equal(old.length, 3);

    if (restoreFirst) await page.send("restoreOriginals");
    page.start("FR");
    await settle();

    // The new pass is already asking, with the old requests still unanswered,
    // and it covers the text the old pass had finished.
    const fresh = page.requests.slice(old.length);
    assert.deepEqual(fresh.map((request) => request.lang), ["FR", "FR"]);
    assert.equal(fresh[0].texts[0], "Paragraph number 0");
    assert.equal(fresh[0].usage, 0);

    // Late old results change nothing and trigger no further old chunks.
    const before = page.texts();
    const storedBefore = { ...page.store };
    old[1].answer();
    old[2].answer();
    const oldResult = await oldPass;
    await settle();
    assert.equal(oldResult.cancelled, true);
    assert.deepEqual(page.texts(), before);
    assert.deepEqual(page.store, storedBefore);
    assert.equal(page.requests.length, old.length + fresh.length);

    await page.finish(old);
    assert.equal(allIn(page, "FR"), true);
    assert.deepEqual(miskeyed(page), []);
    // 70 paragraphs are 5 + 25 + 25 + 15: only the new pass's four requests count.
    assert.equal((await page.state()).usage.totalTokens, 400);
    assert.equal((await page.state()).translating, false);
  });
}

test("a language change after a finished pass translates the whole page again", async () => {
  const page = openPage(paragraphs(8));
  page.start("FI");
  await settle();
  await page.finish();
  assert.equal(allIn(page, "FI"), true);

  const done = page.requests.slice();
  page.start("FR");
  await settle();
  await page.finish(done);
  assert.equal(allIn(page, "FR"), true);
});

test("resuming in another language drops the old pass too", async () => {
  const page = openPage(paragraphs(40));
  page.start("FI");
  await settle();
  const old = page.requests.slice();
  await page.send("pauseScrollTranslation");
  page.send("resumeScrollTranslation", { targetLang: "FR" });
  await settle();
  old.forEach((request) => request.answer());
  await settle();
  await page.finish(old);
  assert.equal(allIn(page, "FR"), true);
  assert.deepEqual(miskeyed(page), []);
});

// Translate into Finnish, let `change` act on the page, then translate into
// German. Returns the page and the texts sent for German.
async function changeLanguageAfter(blocks, change) {
  const page = openPage(blocks);
  page.start("FI");
  await settle();
  await page.finish();
  const old = page.requests.slice();
  await change(page);
  page.start("DE");
  await settle();
  await page.finish(old);
  return { page, sent: page.requests.slice(old.length).flatMap((request) => request.texts) };
}

for (const restoreFirst of [true, false]) {
  test(`a language change keeps text the site updated ${restoreFirst ? "after Restore" : "while it was translated"}`, async () => {
    const block = p("Old price");
    const { page, sent } = await changeLanguageAfter([block, p("Untouched text")], async (current) => {
      if (restoreFirst) await current.send("restoreOriginals");
      block.childNodes[0].nodeValue = "Updated price 123";
    });
    assert.deepEqual(sent, ["Updated price 123", "Untouched text"]);
    assert.deepEqual(page.texts(), ["[DE] Updated price 123", "[DE] Untouched text"]);
    // The outdated original is gone for good, not just skipped once.
    await page.send("restoreOriginals");
    assert.deepEqual(page.texts(), ["Updated price 123", "Untouched text"]);
  });
}

test("a language change brings back the blanked parts of a merged paragraph", async () => {
  const merged = () => p("This is ", new FakeElement("strong", new FakeText("important")), " news today");
  const [same, updated] = [merged(), merged()];
  const { page, sent } = await changeLanguageAfter([same, updated], () => {
    assert.equal(same.childNodes[1].textContent, "");
    updated.childNodes[1].childNodes[0].nodeValue = "urgent";
  });
  assert.deepEqual(sent, ["This is important news today", "This is urgent news today"]);
  assert.deepEqual(page.texts(), ["[DE] This is important news today", "[DE] This is urgent news today"]);
  await page.send("restoreOriginals");
  assert.deepEqual(page.texts(), ["This is important news today", "This is urgent news today"]);
});

test("a language change works while the originals are shown", async () => {
  const updated = p("Old price");
  const { page, sent } = await changeLanguageAfter([p("Untouched text"), updated], (current) => {
    current.clickShowOriginal();
    assert.deepEqual(current.texts(), ["Untouched text", "Old price"]);
    updated.childNodes[0].nodeValue = "Updated price 123";
  });
  assert.deepEqual(sent, ["Untouched text", "Updated price 123"]);
  assert.deepEqual(page.texts(), ["[DE] Untouched text", "[DE] Updated price 123"]);
});

const oldOutcomes = {
  "a failure": (request) => request.respond({ ok: false, error: { message: "old failure" } }),
  "a rejection": (request) => request.reject(new Error("old rejection")),
  "a dead worker": (request) => request.reject(Object.assign(new Error("old worker"), { code: "workerUnreachable" })),
  "a token limit": (request) => request.respond({ ok: true, sessionLimitReached: true, message: "old limit" }),
  "a success": (request) => request.answer()
};
for (const [name, conclude] of Object.entries(oldOutcomes)) {
  test(`${name} in an obsolete pass leaves the new pass's state alone`, async () => {
    const page = openPage(paragraphs(40));
    const oldPass = page.start("FI");
    await settle();
    const old = page.requests.slice();
    await page.send("restoreOriginals");
    page.start("FR");
    await settle();
    page.requests[old.length].answer();
    await settle();
    // Queue a follow-up pass, which the old pass must not swallow.
    page.scroll();
    await page.fireDebounce();

    const snapshot = async () => ({
      state: JSON.stringify(await page.state()),
      indicator: page.indicator(),
      hidden: page.indicatorHidden(),
      progress: page.progress(),
      highlights: page.pendingHighlightCount(),
      requests: page.requests.length,
      texts: page.texts()
    });
    const before = await snapshot();
    assert.equal(JSON.parse(before.state).translating, true);
    assert.ok(JSON.parse(before.state).pendingCount > 0);
    assert.ok(before.highlights > 0);

    old.forEach(conclude);
    assert.equal((await oldPass).cancelled, true);
    await settle();
    assert.deepEqual(await snapshot(), before);

    await page.finish([...old, page.requests[old.length]]);
    assert.equal(allIn(page, "FR"), true);
    assert.equal(await page.fireDebounce(), 1);
  });
}

test("a start with unchanged settings joins the running pass instead of paying twice", async () => {
  const page = openPage(paragraphs(40));
  page.start("FI");
  await settle();
  const second = await page.start("FI");
  assert.equal(second.queued, true);
  assert.equal(page.requests.length, 2);
  await page.finish();
  assert.equal(allIn(page, "FI"), true);
  assert.equal(new Set(page.requests.flatMap((request) => request.texts)).size, 40);
  assert.equal(page.requests.flatMap((request) => request.texts).length, 40);
});

for (const pauseFirst of [false, true]) {
  test(`a start that joins a ${pauseFirst ? "paused" : "running"} pass keeps its session`, async () => {
    const page = openPage(paragraphs(60));
    page.start("FI");
    await settle();
    page.requests[0].answer();
    await settle();
    if (pauseFirst) {
      // One worker sees the pause and stops; the other still waits.
      await page.send("pauseScrollTranslation");
      page.requests[1].answer();
      await settle();
    }
    const usage = (await page.state()).usage.totalTokens;
    assert.equal(usage, pauseFirst ? 200 : 100);

    page.start("FI");
    await settle();
    assert.equal((await page.state()).usage.totalTokens, usage);
    await page.finish();
    await page.fireDebounce();
    await page.finish(page.requests.slice(0, -1));

    assert.equal(allIn(page, "FI"), true);
    const sent = page.requests.flatMap((request) => request.texts);
    assert.equal(sent.length, 60);
    assert.equal(new Set(page.requests.map((request) => request.sessionId)).size, 1);
    assert.equal((await page.state()).usage.totalTokens, page.requests.length * 100);
  });
}

for (const startAgain of [true, false]) {
  test(`an article replaced during a pass is translated ${startAgain ? "after a joining start" : "by the follow-up pass"}`, async () => {
    const article = (name) => new FakeElement("article", ...Array.from({ length: 4 }, (_, i) =>
      p(`${name} paragraph ${i} ${"with plenty of words ".repeat(8)}`)));
    const [before, after] = [article("Old"), article("New")];
    const nav = p("Site navigation");
    const page = openPage([nav, before], { article: true });
    page.start();
    await settle();
    assert.equal(page.requests[0].texts.length, 4);

    before.replaceWith(after);
    if (startAgain) {
      page.start();
    } else {
      page.scroll();
      await page.fireDebounce();
    }
    page.requests[0].answer();
    await settle();
    await page.fireDebounce();
    await page.finish(page.requests.slice(0, 1));

    assert.equal(after.childNodes.every((block) => block.textContent.startsWith("[FI] New")), true);
    // Still limited to the article.
    assert.equal(nav.textContent, "Site navigation");
  });
}

test("a start that finds no running pass resets the session", async () => {
  const page = openPage(paragraphs(5));
  page.start("FI");
  await settle();
  await page.finish();
  assert.equal((await page.state()).usage.totalTokens, 100);
  page.start("FI");
  await settle();
  assert.equal((await page.state()).usage.totalTokens, 0);
});

for (const pauseFirst of [false, true]) {
  test(`a start gets going again when a ${pauseFirst ? "paused" : "running"} pass has hit the token limit`, async () => {
    const page = openPage(paragraphs(60));
    const oldPass = page.start("FI");
    await settle();
    if (pauseFirst) await page.send("pauseScrollTranslation");
    // The limit is reported while the other request is still in flight.
    page.requests[0].answer({ sessionLimitReached: true, message: "limit" });
    await settle();
    const old = page.requests.slice();
    assert.equal(old.length, 2);

    page.start("FI");
    await settle();
    assert.equal(page.requests.length, 4);
    assert.equal(page.requests[2].usage, 0);
    assert.notEqual(page.requests[2].sessionId, old[0].sessionId);

    old[1].answer({ sessionLimitReached: true, message: "limit" });
    assert.equal((await oldPass).cancelled, true);
    await page.finish(old);
    assert.equal((await page.state()).paused, false);
    assert.equal(allIn(page, "FI"), true);
    // What the first request had translated is not sent again.
    const resent = page.requests.slice(2).flatMap((request) => request.texts);
    assert.equal(resent.some((value) => old[0].texts.includes(value)), false);
  });
}

test("a second pass during the cache load sends no duplicate requests", async () => {
  const page = openPage([p("Chair ", link("Mirva Saukkola"), " said hello")], { holdCacheLoad: true });
  page.start();
  await settle();
  assert.equal((await page.state()).translating, true);
  page.scroll();
  await page.fireDebounce();
  page.releaseCacheLoad();
  await settle();
  assert.deepEqual(page.requests.map((request) => request.texts), [["Chair Mirva Saukkola said hello"]]);
  await page.finish();
  await page.fireDebounce();
  assert.equal(page.requests.length, 1);
  assert.equal((await page.state()).translating, false);
});

const stops = {
  Restore: (page) => page.send("restoreOriginals"),
  "the bar's Stop button": (page) => page.clickCancel(),
  Pause: (page) => page.send("pauseScrollTranslation")
};
for (const [name, stop] of Object.entries(stops)) {
  test(`${name} during the cache load keeps cached translations off the page`, async () => {
    const page = openPage([p("Hello there"), p("Not cached")], {
      holdCacheLoad: true,
      cache: { "FI\u001fHello there": "Hei vaan" }
    });
    const pass = page.start();
    await settle();
    await stop(page);
    page.releaseCacheLoad();
    await pass;
    await settle();
    assert.deepEqual(page.texts(), ["Hello there", "Not cached"]);
    assert.equal(page.requests.length, 0);
    assert.equal((await page.state()).translating, false);
  });
}

test("a restart in another language during the cache load translates only into the new one", async () => {
  const page = openPage([p("Hello there")], { holdCacheLoad: true, cache: { "FI\u001fHello there": "Hei vaan" } });
  page.start("FI");
  await settle();
  page.start("FR");
  await settle();
  page.releaseCacheLoad();
  await settle();
  assert.deepEqual(page.requests.map((request) => request.lang), ["FR"]);
  await page.finish();
  assert.deepEqual(page.texts(), ["[FR] Hello there"]);
});

test("every way a pass can end releases the claim", async () => {
  // Nothing to translate.
  const empty = openPage([]);
  await empty.start();
  assert.equal((await empty.state()).translating, false);

  // Collection throws, before any request exists.
  const broken = openPage([p("Hello there")]);
  broken.failNextWalk();
  await assert.rejects(broken.start(), /walker failed/);
  assert.equal((await broken.state()).translating, false);
  broken.start();
  await settle();
  await broken.finish();
  assert.deepEqual(broken.texts(), ["[FI] Hello there"]);

  // The provider fails.
  const failing = openPage([p("Hello there")]);
  const pass = failing.start();
  await settle();
  failing.requests[0].respond({ ok: false, error: { message: "bad schema" } });
  await assert.rejects(pass, /bad schema/);
  const state = await failing.state();
  assert.equal(state.translating, false);
  assert.equal(state.pendingCount, 0);
  assert.equal(state.failed, true);
  assert.match(failing.indicator(), /bad schema/);
});
