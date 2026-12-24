// A page must not be able to make Polylens spend tokens the user didn't allow.
// These drive the real translateVisible loop: messages in, mutations and scroll
// events from the page, clicks on the in-page bar, translateBatch requests out.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const source = (name) =>
  fs.readFileSync(path.join(__dirname, "..", "..", "WebExtension", name), "utf8");
const settle = async () => {
  for (let i = 0; i < 10; i += 1) await new Promise((resolve) => setImmediate(resolve));
};

class Target {
  listeners = {};
  addEventListener(type, listener) {
    (this.listeners[type] ||= []).push(listener);
  }
  emit(type, event = {}) {
    for (const listener of this.listeners[type] || []) listener({ type, target: this, ...event });
  }
}

class Element extends Target {
  nodeType = 1;
  childNodes = [];
  style = {};
  dataset = {};
  attributes = {};
  parentElement = null;
  shadowRoot = null;
  id = "";
  className = "";
  textContent = "";
  classList = { add() {}, remove() {}, toggle() {} };
  constructor(tagName) {
    super();
    this.tagName = tagName.toUpperCase();
  }
  appendChild(child) {
    child.parentElement = this;
    this.childNodes.push(child);
    return child;
  }
  append(...children) {
    children.forEach((child) => this.appendChild(child));
  }
  remove() {}
  getRootNode() {
    return this.parentElement?.getRootNode() ?? this;
  }
  setAttribute(name, value) {
    this.attributes[name] = value;
  }
  getAttribute(name) {
    return this.attributes[name] ?? null;
  }
  matches(selector) {
    return selector.split(",").some((part) => part.trim().toUpperCase() === this.tagName);
  }
  closest(selector) {
    return this.matches(selector) ? this : this.parentElement?.closest(selector) ?? null;
  }
  querySelectorAll() {
    return [];
  }
  querySelector() {
    return null;
  }
  attachShadow() {
    const parts = {};
    this.shadowRoot = { querySelector: (selector) => (parts[selector] ||= new Element("div")) };
    return this.shadowRoot;
  }
}

class Text {
  nodeType = 3;
  isConnected = true;
  parentElement = null;
  constructor(value) {
    this.nodeValue = value;
  }
  getRootNode() {
    return this.parentElement.getRootNode();
  }
  // Every paragraph here is a single node, so nothing is ever out of order.
  compareDocumentPosition() {
    return 4;
  }
}

// `translate(message, requestNumber)` answers each translateBatch.
function loadPage(t, { translate = ok, lang = "" } = {}) {
  t.mock.timers.enable({ apis: ["setTimeout", "setInterval", "Date"], now: 1_000_000 });
  const requests = [];
  const frames = [];
  const document = new Target();
  const window = Object.assign(new Target(), { innerHeight: 768, innerWidth: 1024 });
  const location = { href: "https://example.test/page", hostname: "example.test" };
  let onMessage;
  let mutated;

  const html = new Element("html");
  html.lang = lang;
  Object.assign(document, {
    readyState: "complete",
    hidden: false,
    visibilityState: "visible",
    title: "Page",
    documentElement: html,
    childNodes: [html],
    head: html.appendChild(new Element("head")),
    body: html.appendChild(new Element("body")),
    createElement: (tagName) => new Element(tagName),
    createRange: () => ({
      selectNodeContents() {},
      detach() {},
      getClientRects: () => [{ width: 9, height: 9, top: 0, left: 0, right: 9, bottom: 9 }]
    }),
    createTreeWalker(root, _show, filter) {
      const all = [];
      const visit = (node) => node.nodeType === 3 ? all.push(node) : node.childNodes?.forEach(visit);
      visit(root);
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
    querySelector: () => null,
    querySelectorAll: () => []
  });

  const context = {
    TextEncoder,
    Date,
    Intl,
    clearInterval,
    clearTimeout,
    setInterval,
    setTimeout,
    console: { warn() {} },
    document,
    window,
    location,
    getComputedStyle: () => ({ display: "block", opacity: "1", visibility: "visible" }),
    matchMedia: () => ({ matches: false }),
    requestAnimationFrame: (callback) => (page.holdFrames ? frames.push(callback) : callback()),
    Node: { ELEMENT_NODE: 1, TEXT_NODE: 3, DOCUMENT_POSITION_FOLLOWING: 4 },
    NodeFilter: { FILTER_ACCEPT: 1, FILTER_REJECT: 2, SHOW_TEXT: 4 },
    MutationObserver: class {
      constructor(callback) {
        mutated = callback;
      }
      observe() {}
    },
    browser: {
      runtime: {
        onMessage: { addListener: (listener) => (onMessage = listener) },
        async sendMessage(message) {
          if (message.type !== "translateBatch") return { ok: true, entries: {} };
          requests.push({ ...message, cumulativeUsage: { ...message.cumulativeUsage } });
          return translate(message, requests.length);
        }
      }
    }
  };
  vm.runInNewContext(source("content.js"), context, { filename: "WebExtension/content.js" });

  const page = {
    // Real frames come later, and not at all while the page is hidden.
    holdFrames: false,
    async runFrames() {
      while (frames.length > 0) frames.shift()();
      await settle();
    },
    document,
    window,
    location,
    requests,
    indicator: () => html.childNodes.find((node) => node.id === "__polylensTranslationIndicator"),
    status: () => page.indicator().shadowRoot.querySelector(".text").textContent,
    send: (type) => onMessage({ type }),
    state: () => page.send("getTranslationState"),
    usageSent: () => requests.map((request) => request.cumulativeUsage.totalTokens),
    async translate(type = "translateVisiblePage") {
      const result = onMessage({
        type,
        targetLang: "FI",
        scrollTranslationEnabled: true,
        articleDetectionEnabled: false
      }).catch((error) => ({ error }));
      await settle();
      return result;
    },
    addText(value) {
      const paragraph = document.body.appendChild(new Element("p"));
      paragraph.appendChild(new Text(value));
      mutated([{ type: "childList", target: document.body, addedNodes: [paragraph], removedNodes: [] }]);
    },
    // Lets the scroll debounce (or a longer backoff) run out.
    async wait(ms = 500) {
      t.mock.timers.tick(ms);
      await settle();
    },
    async scroll() {
      document.emit("scroll");
      await page.wait();
    },
    // Resume, Retry and Pause share this button.
    async clickBar(isTrusted) {
      const host = page.indicator();
      document.emit("click", { isTrusted, target: host });
      host.shadowRoot.querySelector(".pause").emit("click", { isTrusted });
      await settle();
    },
    userClick: () => document.emit("click", { isTrusted: true, target: document.body })
  };
  return page;
}

function ok(message) {
  return {
    ok: true,
    usage: { inputTokens: 50, outputTokens: 50, totalTokens: 100 },
    translations: message.segments.map(({ id, text }) => ({ id, text: `[FI] ${text}` }))
  };
}

const failure = (code) => ({ ok: false, error: { code, message: `${code} happened` } });
const limit = (message) => ({ ...ok(message), sessionLimitReached: true, message: "limit used" });

// A. Failures -----------------------------------------------------------------

for (const code of [
  "invalidAPIKey",
  "missingAPIKey",
  "chatGPTSignInRequired",
  "malformedStructuredOutput",
  "quotaExceeded",
  "invalidModel",
  "somethingNew",
  undefined
]) {
  test(`a ${code} failure stops automatic passes until the user retries`, async (t) => {
    let broken = true;
    const page = loadPage(t, { translate: (message) => (broken ? failure(code) : ok(message)) });
    page.addText("Some text");
    await page.translate();

    for (let i = 0; i < 12; i += 1) {
      page.addText(`More text ${i}`);
      await page.wait();
      await page.scroll();
    }
    await page.wait(600_000);
    await page.scroll();

    assert.equal(page.requests.length, 1);
    assert.match(page.status(), new RegExp(`Translation failed — ${code} happened`));
    assert.equal((await page.state()).failed, true, "the popup offers Try Again");

    broken = false;
    await page.clickBar(true);
    assert.equal((await page.state()).failed, false);
    const afterRetry = page.requests.length;
    assert.ok(afterRetry > 1, "Retry sends a request");

    page.addText("Text after recovery");
    await page.wait();
    assert.equal(page.requests.length, afterRetry + 1, "automatic passes run again");
  });
}

test("starting again from the popup lifts the stop too", async (t) => {
  const page = loadPage(t, { translate: (m, n) => (n === 1 ? failure("invalidAPIKey") : ok(m)) });
  page.addText("Some text");
  await page.translate();
  await page.translate();
  page.addText("More text");
  await page.wait();
  assert.equal(page.requests.length, 3);
});

test("a transient failure gets two backed-off automatic retries, then waits for the user", async (t) => {
  const page = loadPage(t, { translate: () => failure("rateLimited") });
  page.addText("Some text");
  await page.translate();

  await page.scroll();
  await page.wait(3_000);
  assert.equal(page.requests.length, 1, "no retry before the backoff ends");
  assert.match(page.status(), /rateLimited happened/);
  await page.wait(2_000);
  assert.equal(page.requests.length, 2);

  await page.scroll();
  await page.wait(20_000);
  assert.equal(page.requests.length, 2, "the second backoff is longer");
  await page.wait(15_000);
  assert.equal(page.requests.length, 3);

  for (let i = 0; i < 10; i += 1) {
    await page.scroll();
    await page.wait(600_000);
  }
  assert.equal(page.requests.length, 3);

  await page.clickBar(true);
  assert.equal(page.requests.length, 4, "the user can still retry");
});

test("progress restores the short backoff", async (t) => {
  const outcomes = ["fail", "fail", "ok", "fail", "fail", "fail"];
  const page = loadPage(t, {
    translate: (message, n) => (outcomes[n - 1] === "ok" ? ok(message) : failure("networkFailure"))
  });
  page.addText("Some text");
  await page.translate();
  for (let i = 0; i < 12; i += 1) {
    page.addText(`More text ${i}`);
    await page.wait(60_000);
  }
  assert.equal(page.requests.length, outcomes.length);
});

// Every odd request fails, every even one succeeds without reporting usage, so
// neither the consecutive count nor the token limit ever stops the page.
const alternating = (message, n) =>
  n % 2 ? failure("networkFailure") : { ...ok(message), usage: undefined };
async function keepReading(page, rounds = 60) {
  for (let i = 0; i < rounds; i += 1) {
    // One paragraph at a time, so every pass is one request.
    if (!(await page.state()).failed) page.addText(`More text ${i} after ${page.requests.length}`);
    page.document.emit("scroll");
    await page.wait(60_000);
  }
}

test("progress doesn't refill the budget of ten failed passes, the user does", async (t) => {
  const page = loadPage(t, { translate: alternating });
  page.addText("Some text");
  await page.translate();
  await keepReading(page);
  assert.equal(page.requests.length, 19, "stopped at the tenth failure");
  assert.match(page.status(), /networkFailure happened/);
  assert.equal((await page.state()).failed, true);

  await page.clickBar(false);
  assert.equal(page.requests.length, 19);
  await page.clickBar(true);
  await keepReading(page);
  assert.equal(page.requests.length, 39, "Retry grants ten more");

  await page.translate();
  await keepReading(page);
  assert.equal(page.requests.length, 59, "and so does a new start");
});

for (const byUser of [true, false]) {
  test(`a URL change by the ${byUser ? "user refills" : "page doesn't refill"} the failure budget`, async (t) => {
    const page = loadPage(t, { translate: alternating });
    page.addText("Some text");
    await page.translate();
    await keepReading(page, 17);
    assert.equal(page.requests.length, 18, "nine failures so far");

    if (byUser) page.userClick();
    page.location.href = "https://example.test/next";
    await keepReading(page);
    assert.equal(page.requests.length, byUser ? 37 : 19);
  });
}

test("a scroll already waiting when the pass fails doesn't slip past the stop", async (t) => {
  let answer;
  const page = loadPage(t, { translate: () => new Promise((resolve) => (answer = resolve)) });
  page.addText("Some text");
  page.translate();
  await settle();
  page.document.emit("scroll");
  answer(failure("invalidAPIKey"));
  await settle();
  await page.wait();
  assert.equal(page.requests.length, 1);
});

test("returning to the tab doesn't retry a pass that failed for good while hidden", async (t) => {
  let answer;
  const page = loadPage(t, { translate: () => new Promise((resolve) => (answer = resolve)) });
  page.addText("Some text");
  page.translate();
  await settle();
  page.document.hidden = true;
  page.document.emit("visibilitychange");
  answer(failure("malformedStructuredOutput"));
  await settle();
  page.document.hidden = false;
  page.document.emit("visibilitychange");
  await page.wait();

  assert.equal(page.requests.length, 1);
  assert.match(page.status(), /malformedStructuredOutput happened/);
  assert.equal((await page.state()).failed, true);
});

for (const [code, later] of [["invalidAPIKey", 0], ["networkFailure", 1]]) {
  test(`a pass queued before a ${code} failure doesn't bypass the limit`, async (t) => {
    const answers = [];
    const page = loadPage(t, { translate: () => new Promise((resolve) => answers.push(resolve)) });
    page.addText("Some text");
    page.translate();
    await settle();

    // The page fakes leaving and returning just before the reply arrives.
    page.holdFrames = true;
    page.window.emit("pagehide");
    page.document.emit("visibilitychange");
    answers.shift()(failure(code));
    await settle();
    await page.runFrames();

    assert.equal(page.requests.length, 1);
    assert.match(page.status(), new RegExp(`${code} happened`));
    const state = await page.state();
    assert.equal(state.failed, true);
    assert.equal(state.paused, false);

    await page.wait(4_900);
    assert.equal(page.requests.length, 1);
    await page.wait(600);
    assert.equal(page.requests.length, 1 + later, "a backoff only delays the queued pass");
  });
}

for (const type of ["translateVisiblePage", "startTranslateVisiblePage", "resumeScrollTranslation"]) {
  test(`${type} runs even if an older request fails while its frames are pending`, async (t) => {
    const answers = [];
    const page = loadPage(t, { translate: () => new Promise((resolve) => answers.push(resolve)) });
    page.addText("Some text");
    page.translate();
    await settle();

    page.holdFrames = true;
    page.translate(type);
    await settle();
    answers.shift()(failure("invalidAPIKey"));
    await settle();
    assert.equal(page.requests.length, 1);
    await page.runFrames();
    assert.equal(page.requests.length, 2);
  });
}

test("automatic passes stand down while a start waits for its frames", async (t) => {
  const page = loadPage(t, { translate: () => failure("invalidAPIKey") });
  page.addText("Some text");
  page.holdFrames = true;
  page.translate();
  await page.scroll();
  await page.scroll();
  assert.equal(page.requests.length, 0);
  await page.runFrames();
  await page.scroll();
  assert.equal(page.requests.length, 1, "one start, one request");
  assert.match(page.status(), /invalidAPIKey happened/);
});

test("two starts in a row cause one pass", async (t) => {
  const page = loadPage(t, { translate: () => failure("invalidAPIKey") });
  page.addText("Some text");
  page.holdFrames = true;
  page.translate();
  page.translate();
  await page.runFrames();
  await page.scroll();
  assert.equal(page.requests.length, 1);
});

for (const name of ["Restore", "Stop"]) {
  test(`${name} drops a start that is still waiting`, async (t) => {
    const page = loadPage(t);
    page.addText("Some text");
    await page.translate();
    page.addText("More text");
    page.holdFrames = true;
    const undo = async () => {
      if (name === "Restore") await page.send("restoreOriginals");
      else page.indicator().shadowRoot.querySelector(".cancel").emit("click", { isTrusted: true });
    };
    page.translate();
    await undo();
    await page.runFrames();
    await page.scroll();
    assert.equal(page.requests.length, 1);
    assert.equal((await page.state()).enabled, false);

    // Undone and started again before the first start's frames run.
    page.translate();
    await undo();
    page.translate();
    await page.runFrames();
    assert.equal(page.requests.length, 2);
    page.addText("Even more text");
    await page.wait();
    assert.equal(page.requests.length, 3, "automatic passes run again");
  });
}

test("a start waits out a page that stays hidden, then runs once", async (t) => {
  const page = loadPage(t, { translate: () => failure("invalidAPIKey") });
  page.addText("Some text");
  page.holdFrames = true;
  page.translate();
  page.document.hidden = true;
  page.document.emit("visibilitychange");
  page.addText("More text");
  await page.wait(3_600_000);
  page.document.hidden = false;
  page.document.emit("visibilitychange");
  await page.runFrames();
  await page.scroll();
  assert.equal(page.requests.length, 1);
});

test("Resume runs at once and replaces a waiting start", async (t) => {
  const page = loadPage(t);
  page.addText("Some text");
  await page.translate();
  page.addText("More text");
  page.holdFrames = true;
  page.translate();
  await settle();
  await page.clickBar(true); // pause
  await page.clickBar(true); // resume
  assert.equal(page.requests.length, 2);
  await page.runFrames();
  page.addText("Even more text");
  await page.wait();
  assert.equal(page.requests.length, 3);
});

test("a start that joins a failing pass shows the error and sends nothing more", async (t) => {
  const answers = [];
  const page = loadPage(t, { translate: () => new Promise((resolve) => answers.push(resolve)) });
  page.addText("Some text");
  page.translate();
  await settle();
  page.translate();
  await settle();
  answers.shift()(failure("invalidAPIKey"));
  await settle();
  await page.scroll();
  await page.wait(600_000);
  assert.equal(page.requests.length, 1);
  assert.match(page.status(), /invalidAPIKey happened/);
  assert.equal((await page.state()).failed, true);
});

test("a chunk that succeeds beside a failing one doesn't refill the retries", async (t) => {
  const page = loadPage(t, {
    translate: (message) =>
      message.segments.some(({ text }) => text.startsWith("Failing")) ? failure("networkFailure") : ok(message)
  });
  // The first chunk holds five segments, so new text always goes in another.
  for (let i = 0; i < 5; i += 1) page.addText(`Failing ${i}`);
  page.addText("Fine");
  await page.translate();
  const requests = [page.requests.length];
  for (const ms of [5_000, 5_000, 25_000, 600_000, 600_000]) {
    page.addText(`Fine after ${requests.length}, ${ms}`);
    await page.wait(ms);
    requests.push(page.requests.length);
  }
  assert.deepEqual(requests, [2, 4, 4, 6, 6, 6]);
});

for (const codes of [
  ["networkFailure", "invalidAPIKey"],
  ["invalidAPIKey", "networkFailure"],
  ["networkFailure", "somethingNew"]
]) {
  test(`${codes.join(" then ")} in one pass counts as permanent`, async (t) => {
    const answers = [];
    const page = loadPage(t, { translate: () => new Promise((resolve) => answers.push(resolve)) });
    for (let i = 0; i < 12; i += 1) page.addText(`Paragraph ${i}`);
    page.translate();
    await settle();
    assert.equal(answers.length, 2);
    for (const code of codes) {
      answers.shift()(failure(code));
      await settle();
    }
    const permanent = codes.find((code) => code !== "networkFailure");
    assert.match(page.status(), new RegExp(`${permanent} happened`));
    await page.scroll();
    await page.wait(600_000);
    assert.equal(page.requests.length, 2);
  });
}

for (const [code, paused] of [["networkFailure", true], ["invalidAPIKey", false]]) {
  test(`an unreachable worker ${paused ? "outranks" : "yields to"} ${code}`, async (t) => {
    const page = loadPage(t, { translate: (m, n) => (n === 1 ? failure(code) : new Promise(() => {})) });
    for (let i = 0; i < 12; i += 1) page.addText(`Paragraph ${i}`);
    page.translate();
    await settle();
    await page.wait(80_000);
    assert.equal((await page.state()).paused, paused);
    assert.match(page.status(), paused ? /Quit Safari/ : /invalidAPIKey happened/);
    await page.scroll();
    await page.wait(600_000);
    assert.equal(page.requests.length, 2);
  });
}

test("an unreachable worker still pauses, and Resume tries again", async (t) => {
  const page = loadPage(t, { translate: (m, n) => (n === 1 ? new Promise(() => {}) : ok(m)) });
  page.addText("Some text");
  page.translate();
  await settle();
  await page.wait(80_000);
  assert.equal((await page.state()).paused, true);
  assert.match(page.status(), /Quit Safari/);
  await page.scroll();
  assert.equal(page.requests.length, 1);
  await page.clickBar(true);
  assert.equal(page.requests.length, 2);
});

test("background.js keeps the native error code", async () => {
  let onMessage;
  const event = { addListener() {} };
  const context = {
    console: { warn() {} },
    setTimeout: () => 0,
    browser: {
      commands: { onCommand: event },
      runtime: {
        onMessage: { addListener: (listener) => (onMessage = listener) },
        sendNativeMessage: async () => failure("invalidAPIKey")
      }
    }
  };
  vm.runInNewContext(source("background.js"), context);
  const response = await onMessage({ type: "translateBatch", segments: [] });
  assert.equal(response.ok, false);
  assert.equal(response.error.code, "invalidAPIKey");
  assert.equal(response.error.message, "invalidAPIKey happened");
});

// Texts the provider leaves out ---------------------------------------------------

const timesAsked = (page, wanted) =>
  page.requests.filter(({ segments }) => segments.some(({ text }) => text === wanted)).length;
// Answers that never contain "Odd": returned empty, or dropped. Like the native
// clients, dropping everything is an error, not a successful answer.
const withoutOdd = (how) => (message) => {
  const answer = ok(message);
  const isOdd = ({ text }) => text === "[FI] Odd";
  answer.translations = how === "empty"
    ? answer.translations.map((item) => (isOdd(item) ? { ...item, text: "" } : item))
    : answer.translations.filter((item) => !isOdd(item));
  return answer.translations.length > 0 ? answer : failure("malformedStructuredOutput");
};

test("a paragraph always answered with empty text is asked for three times", async (t) => {
  const page = loadPage(t, { translate: withoutOdd("empty") });
  page.addText("Odd");
  await page.translate();
  for (let i = 0; i < 12; i += 1) await page.scroll();
  assert.equal(page.requests.length, 3);
  assert.equal(page.status(), "Translation active");
  assert.equal((await page.state()).failed, false);

  page.addText("Normal");
  await page.wait();
  assert.equal(page.requests.length, 4, "other text is still translated");
  assert.equal(timesAsked(page, "Odd"), 3);
});

test("a segment always dropped beside others is asked for three times", async (t) => {
  const page = loadPage(t, { translate: withoutOdd("dropped") });
  page.addText("Odd");
  page.addText("Neighbour");
  await page.translate();
  for (let i = 0; i < 8; i += 1) {
    page.addText(`Neighbour ${i}`);
    await page.wait();
  }
  assert.equal(timesAsked(page, "Odd"), 3);
  assert.equal(timesAsked(page, "Neighbour 7"), 1);
  assert.equal((await page.state()).failed, false);
});

test("the follow-up pass on a static page counts as asking", async (t) => {
  const page = loadPage(t, { translate: withoutOdd("empty") });
  page.addText("Odd");
  page.addText("Neighbour");
  await page.translate();
  await page.wait();
  assert.equal(timesAsked(page, "Odd"), 2);
  for (let i = 0; i < 5; i += 1) await page.scroll();
  assert.equal(timesAsked(page, "Odd"), 3);
});

for (const code of ["malformedStructuredOutput", "invalidResponse"]) {
  test(`a dropped text that fails alone with ${code} doesn't stop the page`, async (t) => {
    const page = loadPage(t, {
      translate(message) {
        const answer = withoutOdd("dropped")(message);
        return answer.ok ? answer : failure(code);
      }
    });
    page.addText("Odd");
    page.addText("Neighbour");
    await page.translate();
    await page.wait();
    assert.equal(page.requests.length, 2, "the follow-up asked for it alone");
    assert.equal(page.status(), "Translation active");
    assert.equal((await page.state()).failed, false);

    for (let i = 0; i < 12; i += 1) await page.scroll();
    assert.equal(timesAsked(page, "Odd"), 3);

    page.addText("Added later");
    await page.wait();
    assert.equal(timesAsked(page, "Added later"), 1);
    assert.equal(page.requests.length, 4);
    assert.equal(page.status(), "Translation active");
  });
}

for (const [name, text, code] of [
  ["a first request without anything usable", "", "malformedStructuredOutput"],
  ["a dropped text beside a new one", "New", "malformedStructuredOutput"],
  ["a dropped text that is truncated", "", "responseTruncated"]
]) {
  test(`${name} still stops the page`, async (t) => {
    const first = name.startsWith("a first");
    const page = loadPage(t, {
      translate: (m, n) => (n === 1 && !first ? withoutOdd("dropped")(m) : failure(code))
    });
    page.addText("Odd");
    if (!first) page.addText("Neighbour");
    await page.translate();
    if (text) page.addText(text);
    await page.wait();
    const sent = page.requests.length;
    assert.equal(sent, first ? 1 : 2);
    assert.match(page.status(), new RegExp(`${code} happened`));
    page.addText("Added later");
    await page.wait(600_000);
    assert.equal(page.requests.length, sent);
  });
}

test("a dropped text that fails alone doesn't restore the short backoff", async (t) => {
  const page = loadPage(t, {
    translate: (m, n) => (n === 2 || n === 4 ? failure("networkFailure") : withoutOdd("dropped")(m))
  });
  page.addText("Odd");
  page.addText("Neighbour");
  await page.translate();
  await page.wait();
  assert.equal(page.requests.length, 2);
  await page.scroll();
  await page.wait(5_000);
  assert.equal(page.requests.length, 3, "failed alone, after the first backoff");
  assert.equal(page.status(), "Translation active");
  await page.scroll();
  assert.equal(page.requests.length, 4);
  await page.scroll();
  await page.wait(20_000);
  assert.equal(page.requests.length, 4, "the second network failure waits longer");
  await page.wait(15_000);
  assert.equal(page.requests.length, 5);
});

test("another failing request in the pass still decides", async (t) => {
  // Five odd texts fill the first chunk, so they are always asked for together.
  const page = loadPage(t, {
    translate(message) {
      if (message.segments.some(({ text }) => text === "New")) return failure("invalidAPIKey");
      if (!message.segments[0].text.startsWith("Odd")) return ok(message);
      const answer = ok(message);
      answer.translations.forEach((item) => (item.text = ""));
      return page.requests.length <= 2 ? answer : failure("malformedStructuredOutput");
    }
  });
  for (let i = 0; i < 5; i += 1) page.addText(`Odd ${i}`);
  page.addText("Neighbour");
  await page.translate();
  page.addText("New");
  await page.wait();
  assert.equal(page.requests.length, 4);
  assert.match(page.status(), /invalidAPIKey happened/);
  await page.wait(600_000);
  await page.scroll();
  assert.equal(page.requests.length, 4);
});

for (const [name, act, asked] of [
  ["a start", (page) => page.translate(), 6],
  ["Resume", async (page) => {
    await page.clickBar(true); // pause
    await page.clickBar(true); // resume
  }, 6],
  ["following a link", async (page) => {
    page.userClick();
    page.location.href = "https://example.test/next";
  }, 6],
  ["the page changing its own URL", async (page) => {
    page.location.href = "https://example.test/next";
  }, 3]
]) {
  test(`${name} ${asked === 6 ? "asks" : "doesn't ask"} again for a text left out before`, async (t) => {
    const page = loadPage(t, { translate: withoutOdd("empty") });
    page.addText("Odd");
    await page.translate();
    for (let i = 0; i < 5; i += 1) await page.scroll();
    assert.equal(timesAsked(page, "Odd"), 3);

    await act(page);
    for (let i = 0; i < 5; i += 1) {
      page.addText(`More text ${i}`);
      await page.wait();
    }
    assert.equal(timesAsked(page, "Odd"), asked);
  });
}

test("failed requests don't count as leaving a text out", async (t) => {
  const page = loadPage(t, {
    translate: (m, n) => (n <= 2 ? failure("networkFailure") : withoutOdd("empty")(m))
  });
  page.addText("Odd");
  await page.translate();
  for (let i = 0; i < 8; i += 1) {
    page.document.emit("scroll");
    await page.wait(60_000);
  }
  assert.equal(timesAsked(page, "Odd"), 5);
});

// B. Sessions -------------------------------------------------------------------

test("a page that keeps rewriting its URL still accumulates usage", async (t) => {
  const page = loadPage(t);
  page.addText("Some text");
  await page.translate();
  for (let i = 0; i < 3; i += 1) {
    page.location.href = `https://example.test/page?${i}`;
    page.window.emit("popstate", { isTrusted: true }); // history.back() looks like this
    page.document.emit("click", { isTrusted: false, target: page.document.body });
    page.addText(`More text ${i}`);
    await page.wait();
  }
  assert.deepEqual(page.usageSent(), [0, 100, 200, 300]);
});

test("following a link inside a single-page app grants one fresh allowance", async (t) => {
  const page = loadPage(t);
  page.addText("Some text");
  await page.translate();

  page.userClick();
  page.location.href = "https://example.test/next";
  page.addText("Next page");
  await page.wait();

  // The site tidies its own URL afterwards: same visit, same allowance.
  page.location.href = "https://example.test/next?ref=1";
  page.addText("Rest of the page");
  await page.wait();
  assert.deepEqual(page.usageSent(), [0, 0, 100]);

  page.document.emit("keydown", { isTrusted: true, key: "Enter", target: page.document.body });
  page.location.href = "https://example.test/search";
  page.addText("Search results");
  await page.wait();
  assert.deepEqual(page.usageSent(), [0, 0, 100, 0]);
});

test("scrolling keys and the Polylens bar don't count as navigating", async (t) => {
  const page = loadPage(t);
  page.addText("Some text");
  await page.translate();
  page.document.emit("keydown", { isTrusted: true, key: " ", target: page.document.body });
  page.document.emit("click", { isTrusted: true, target: page.indicator() });
  page.location.href = "https://example.test/page?2";
  page.addText("More text");
  await page.wait();
  assert.deepEqual(page.usageSent(), [0, 100]);
});

test("an in-page anchor keeps the session, a hash route starts a new one", async (t) => {
  const page = loadPage(t);
  page.addText("Some text");
  await page.translate();

  page.userClick();
  page.location.href = "https://example.test/page#section";
  page.addText("Section");
  await page.wait();
  assert.deepEqual(page.usageSent(), [0, 100]);

  for (const route of ["#/inbox", "#!/sent"]) {
    page.userClick();
    page.location.href = `https://example.test/page${route}`;
    page.addText(`Text at ${route}`);
    await page.wait();
  }
  assert.deepEqual(page.usageSent(), [0, 100, 0, 0]);
});

test("'translate anyway' survives anchors and the page's own URL changes", async (t) => {
  const page = loadPage(t, { lang: "fi" });
  page.addText("Eka teksti");
  assert.equal((await page.translate()).skippedSameLanguage, true);
  await page.clickBar(true);
  assert.equal(page.requests.length, 1);

  page.location.href = "https://example.test/page?part=2";
  page.addText("Toka teksti");
  await page.wait();
  assert.equal(page.requests.length, 2);

  page.userClick();
  page.location.href = "https://example.test/page?part=2#section";
  page.addText("Kolmas teksti");
  await page.wait();
  assert.equal((await page.state()).paused, false);
  assert.equal(page.requests.length, 3);

  // A page the user opened is checked again.
  page.location.href = "https://example.test/next";
  page.addText("Uusi sivu");
  await page.wait();
  assert.equal((await page.state()).paused, true);
  assert.equal(page.requests.length, 3);
});

// C. Scripted clicks --------------------------------------------------------------

test("only a real click resumes past the token limit", async (t) => {
  const page = loadPage(t, { translate: (m, n) => (n === 1 ? limit(m) : ok(m)) });
  page.addText("Some text");
  await page.translate();
  assert.equal((await page.state()).paused, true);
  page.addText("More text");

  await page.clickBar(false);
  await page.wait();
  assert.equal((await page.state()).paused, true);
  assert.equal(page.requests.length, 1);

  await page.clickBar(true);
  assert.equal((await page.state()).paused, false);
  assert.deepEqual(page.usageSent(), [0, 0]);

  // That click bought one allowance, not another for the next URL change.
  page.location.href = "https://example.test/page?2";
  page.addText("Even more text");
  await page.wait();
  assert.deepEqual(page.usageSent(), [0, 0, 100]);
});

test("only a real click retries a failed pass", async (t) => {
  const page = loadPage(t, { translate: () => failure("invalidAPIKey") });
  page.addText("Some text");
  await page.translate();
  await page.clickBar(false);
  assert.equal(page.requests.length, 1);
  await page.clickBar(true);
  assert.equal(page.requests.length, 2);
});
