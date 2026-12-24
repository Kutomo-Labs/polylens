// What happens when a site changes text that Polylens has translated, or is
// translating. These tests run the real content.js through its message listener
// and its own timers, against a small fake DOM with a working tree walker and
// MutationObserver.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const SOURCE = fs.readFileSync(path.join(__dirname, "..", "..", "WebExtension", "content.js"), "utf8");

class FakeNode {
  constructor(page) {
    this.page = page;
    this.parentNode = null;
  }

  get parentElement() {
    return this.parentNode;
  }

  get isConnected() {
    let node = this;
    while (node.parentNode) node = node.parentNode;
    return node === this.page.root;
  }

  get previousSibling() {
    const siblings = this.parentNode?.childNodes || [];
    return siblings[siblings.indexOf(this) - 1] || null;
  }

  getRootNode() {
    return this.page.document;
  }

  remove() {
    const parent = this.parentNode;
    if (!parent) return;
    parent.childNodes.splice(parent.childNodes.indexOf(this), 1);
    this.parentNode = null;
    this.page.record({ type: "childList", target: parent, addedNodes: [], removedNodes: [this] }, parent);
  }

  // Only answers "preceding or following?", for nodes in the same tree.
  compareDocumentPosition(other) {
    const order = [];
    const visit = (node) => {
      order.push(node);
      (node.childNodes || []).forEach(visit);
    };
    visit(this.page.root);
    return order.indexOf(other) > order.indexOf(this) ? 4 : 2;
  }
}

class FakeText extends FakeNode {
  constructor(page, value) {
    super(page);
    this.value = value;
  }

  get nodeType() {
    this.page.visits += 1;
    return 3;
  }

  get nodeValue() {
    return this.value;
  }

  // Like a browser, records every assignment, even one that changes nothing.
  set nodeValue(value) {
    this.value = String(value);
    this.page.record({ type: "characterData", target: this }, this);
  }

  get textContent() {
    return this.value;
  }
}

class FakeElement extends FakeNode {
  constructor(page, tagName) {
    super(page);
    this.nodeType = 1;
    this.tagName = tagName.toUpperCase();
    this.childNodes = [];
    this.style = {};
    this.dataset = {};
    this.classList = { add() {}, remove() {}, toggle() {} };
    this.listeners = {};
    this.shadowRoot = null;
  }

  append(...children) {
    this.insertBefore(null, ...children);
  }

  insertBefore(next, ...children) {
    for (const child of children) child.remove();
    this.insert(next, children, []);
  }

  insert(next, children, removedNodes) {
    for (const child of children) child.parentNode = this;
    const index = next ? this.childNodes.indexOf(next) : this.childNodes.length;
    this.childNodes.splice(index, 0, ...children);
    this.page.record({ type: "childList", target: this, addedNodes: children, removedNodes }, this);
  }

  // Removes empty text nodes, as in a browser. (No test needs adjacent text
  // nodes merged.)
  normalize() {
    for (const child of [...this.childNodes]) {
      if (child.nodeType === 1) child.normalize();
      else if (child.nodeValue === "") child.remove();
    }
  }

  appendChild(child) {
    this.append(child);
    return child;
  }

  replaceChildren(...children) {
    const removedNodes = this.childNodes;
    for (const child of removedNodes) child.parentNode = null;
    this.childNodes = [];
    this.insert(null, children, removedNodes);
  }

  get textContent() {
    return this.childNodes.map((child) => child.textContent).join("");
  }

  set textContent(value) {
    this.replaceChildren(new FakeText(this.page, value));
  }

  attachShadow() {
    // The indicator only needs each control to exist and be clickable.
    const controls = new Map();
    this.shadowRoot = {
      querySelector: (selector) => {
        if (!controls.has(selector)) controls.set(selector, new FakeElement(this.page, "button"));
        return controls.get(selector);
      }
    };
    return this.shadowRoot;
  }

  addEventListener(type, listener) {
    this.listeners[type] = listener;
  }

  setAttribute() {}

  matches(selector) {
    return selector.split(",").some((part) => part.trim().toUpperCase() === this.tagName);
  }

  closest(selector) {
    let element = this;
    while (element && !element.matches(selector)) element = element.parentNode;
    return element;
  }

  querySelector(selector) {
    for (const child of this.childNodes) {
      if (child.nodeType !== 1) continue;
      const match = child.matches(selector) ? child : child.querySelector(selector);
      if (match) return match;
    }
    return null;
  }
}

function defaultTranslation(text) {
  return `[FI] ${text}`;
}

// Loads content.js on a page. `translate` maps a source text to its translation
// and `latency` delays each provider answer.
function openPage(t, { translate = defaultTranslation, latency = 0 } = {}) {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"], now: 1_800_000_000_000 });

  let observer = null;
  let records = [];
  const page = {
    requests: [],
    // Text nodes content.js has looked at, by walking the tree.
    visits: 0,
    // Pending timers for text that has to stay put before it is sent again.
    settleTimers: new Set(),
    record(record, node) {
      if (!observer || !node.isConnected) return;
      if (records.length === 0) {
        queueMicrotask(() => {
          const batch = records;
          records = [];
          observer(batch);
        });
      }
      records.push(record);
    }
  };
  page.root = new FakeElement(page, "html");
  page.body = new FakeElement(page, "body");
  page.root.append(page.body);

  const isHidden = (node) => Boolean(node) && (node.style?.display === "none" || isHidden(node.parentNode));
  const elementsById = (node, id) => node.id === id
    ? node
    : (node.childNodes || []).map((child) => elementsById(child, id)).find(Boolean);
  page.document = {
    readyState: "complete",
    hidden: false,
    visibilityState: "visible",
    head: null,
    body: page.body,
    documentElement: page.root,
    addEventListener() {},
    createElement: (tagName) => new FakeElement(page, tagName),
    createRange() {
      let node = null;
      return {
        detach() {},
        selectNodeContents(target) { node = target; },
        // Blank text has no box, which is what hides blanked nodes from a pass.
        getClientRects: () => node.isConnected && node.textContent.trim() && !isHidden(node)
          ? [{ width: 100, height: 20, top: 0, left: 0, right: 100, bottom: 20 }]
          : []
      };
    },
    createTreeWalker(root, _show, filter) {
      const nodes = [];
      const visit = (node) => {
        if (node instanceof FakeText) nodes.push(node);
        (node.childNodes || []).forEach(visit);
      };
      visit(root === page.document ? page.body : root);
      return {
        currentNode: null,
        nextNode() {
          return this.step(1);
        },
        previousNode() {
          return this.step(-1);
        },
        step(direction) {
          for (let i = nodes.indexOf(this.currentNode) + direction; nodes[i]; i += direction) {
            page.visits += 1;
            if (!filter || filter.acceptNode(nodes[i]) === 1) {
              this.currentNode = nodes[i];
              return nodes[i];
            }
          }
          return null;
        }
      };
    },
    getElementById: (id) => elementsById(page.root, id) || null,
    querySelectorAll: () => []
  };

  let onMessage = null;
  const context = {
    TextEncoder,
    Date,
    browser: { runtime: {
      onMessage: { addListener(listener) { onMessage = listener; } },
      async sendMessage(message) {
        if (message.type !== "translateBatch") return { ok: true };
        const texts = message.segments.map((segment) => segment.text);
        page.requests.push(...texts);
        if (latency > 0) await new Promise((resolve) => setTimeout(resolve, latency));
        return {
          ok: true,
          translations: message.segments.map(({ id, text }) => ({ id, text: translate(text) }))
        };
      }
    } },
    clearInterval,
    clearTimeout(timer) {
      page.settleTimers.delete(timer);
      clearTimeout(timer);
    },
    console,
    document: page.document,
    getComputedStyle: (element) => ({ display: element.style.display || "block", opacity: "1", visibility: "visible" }),
    location: { href: "https://example.test/", hostname: "example.test" },
    MutationObserver: class {
      constructor(callback) { this.callback = callback; }
      observe() { observer = this.callback; }
    },
    Node: { ELEMENT_NODE: 1, TEXT_NODE: 3, DOCUMENT_POSITION_FOLLOWING: 4 },
    NodeFilter: { FILTER_ACCEPT: 1, FILTER_REJECT: 2, SHOW_TEXT: 4 },
    requestAnimationFrame: (callback) => callback(),
    setInterval,
    setTimeout(callback, delay) {
      const timer = setTimeout(callback, delay);
      if (callback.name === "scheduleScrollTranslation") page.settleTimers.add(timer);
      return timer;
    },
    window: { addEventListener() {}, innerHeight: 768, innerWidth: 1024 }
  };
  vm.runInNewContext(SOURCE, context, { filename: "WebExtension/content.js" });

  page.send = (type, extra = {}) => onMessage({
    type,
    targetLang: "FI",
    scrollTranslationEnabled: true,
    articleDetectionEnabled: false,
    ...extra
  });
  // Lets time pass in small steps so that each timer's promises settle first.
  page.wait = async (ms) => {
    for (let elapsed = 0; elapsed <= ms; elapsed += 50) {
      await new Promise((resolve) => setImmediate(resolve));
      if (elapsed < ms) t.mock.timers.tick(50);
    }
  };
  page.translate = async (extra) => {
    page.send("startTranslateVisiblePage", extra);
    await page.wait(latency + 1000);
  };
  page.click = (selector) => page.document.getElementById("__polylensTranslationIndicator")
    .shadowRoot.querySelector(selector).listeners.click({ isTrusted: true });
  page.text = (value) => new FakeText(page, value);
  page.add = (tagName, ...children) => {
    const element = page.element(tagName, ...children);
    page.body.append(element);
    return element;
  };
  page.element = (tagName, ...children) => {
    const element = new FakeElement(page, tagName);
    element.append(...children);
    return element;
  };
  return page;
}

function emphasisParagraph(page) {
  const first = page.text("This is ");
  const bold = page.text("important");
  const last = page.text(" news for everyone.");
  const strong = page.element("strong", bold);
  return { first, bold, last, strong, block: page.add("p", first, strong, last) };
}

function linkParagraph(page) {
  const before = page.text("Chair ");
  const link = page.text("Mirva Saukkola");
  const after = page.text(" said hello.");
  return { before, link, after, block: page.add("p", before, page.element("a", link), after) };
}

test("text the site changes after translation is translated, and Restore keeps it", async (t) => {
  const page = openPage(t);
  const headline = page.text("Old headline");
  page.add("p", headline);
  await page.translate();
  assert.equal(headline.nodeValue, "[FI] Old headline");

  headline.nodeValue = "New headline";
  await page.wait(1000);
  assert.equal(headline.nodeValue, "[FI] New headline");
  assert.deepEqual(page.requests, ["Old headline", "New headline"]);

  page.send("restoreOriginals");
  assert.equal(headline.nodeValue, "New headline");
});

test("Restore leaves a site edit alone even before the next pass has seen it", async (t) => {
  const page = openPage(t);
  const { first, bold, last } = emphasisParagraph(page);
  await page.translate();

  bold.nodeValue = "urgent";
  page.send("restoreOriginals");
  assert.deepEqual([first.nodeValue, bold.nodeValue, last.nodeValue], ["This is ", "urgent", " news for everyone."]);
});

test("Restore never writes to nodes that were collected but not translated", async (t) => {
  const page = openPage(t, { translate: () => "" });
  const node = page.text("Never answered");
  page.add("p", node);
  await page.translate();

  node.nodeValue = "Changed by the site";
  page.send("restoreOriginals");
  assert.equal(node.nodeValue, "Changed by the site");
});

test("a late translation does not replace text the site changed meanwhile", async (t) => {
  const page = openPage(t, { latency: 2000 });
  const node = page.text("Old text");
  page.add("p", node);
  page.send("startTranslateVisiblePage");
  await page.wait(500);

  node.nodeValue = "New text";
  await page.wait(1600);
  assert.equal(node.nodeValue, "New text");

  await page.wait(3000);
  assert.equal(node.nodeValue, "[FI] New text");
  page.send("restoreOriginals");
  assert.equal(node.nodeValue, "New text");
});

test("one node changing in flight holds back the whole paragraph", async (t) => {
  for (const build of [emphasisParagraph, linkParagraph]) {
    await t.test(build.name, async (t) => {
      const page = openPage(t, { latency: 2000 });
      const { block, last, after } = build(page);
      const node = last || after;
      page.send("startTranslateVisiblePage");
      await page.wait(500);

      node.nodeValue = " and more.";
      const current = block.textContent;
      await page.wait(1600);
      assert.equal(block.textContent, current);
      await page.wait(3000);
      assert.equal(block.textContent, `[FI] ${current}`);
    });
  }
});

test("part of a paragraph being replaced in flight does not duplicate it", async (t) => {
  const page = openPage(t, { latency: 2000 });
  const { block, strong } = emphasisParagraph(page);
  page.send("startTranslateVisiblePage");
  await page.wait(500);

  strong.textContent = "urgent";
  await page.wait(1600);
  assert.equal(block.textContent, "This is urgent news for everyone.");
  await page.wait(3000);
  assert.equal(block.textContent, "[FI] This is urgent news for everyone.");
});

test("a second translate and Restore cycle uses the text of that cycle", async (t) => {
  const page = openPage(t);
  const single = page.text("First version");
  page.add("p", single);
  const { before, after, block } = linkParagraph(page);
  await page.translate();
  page.send("restoreOriginals");
  assert.equal(single.nodeValue, "First version");

  single.nodeValue = "Second version";
  before.nodeValue = "Member ";
  after.nodeValue = " waved.";
  await page.translate();
  assert.equal(single.nodeValue, "[FI] Second version");
  assert.equal(block.textContent, "[FI] Member Mirva Saukkola waved.");

  page.send("restoreOriginals");
  assert.equal(single.nodeValue, "Second version");
  assert.equal(block.textContent, "Member Mirva Saukkola waved.");
});

test("changing any node of a translated paragraph retranslates all of it", async (t) => {
  // `last` received the whole translation; the other two were blanked.
  for (const name of ["first", "bold", "last"]) {
    await t.test(name, async (t) => {
      const page = openPage(t);
      const nodes = emphasisParagraph(page);
      await page.translate();
      assert.equal(nodes.last.nodeValue, "[FI] This is important news for everyone.");
      assert.equal(nodes.first.nodeValue + nodes.bold.nodeValue, "");

      const expected = { first: "This is ", bold: "important", last: " news for everyone." };
      expected[name] = ` changed ${name} `;
      const current = expected.first + expected.bold + expected.last;
      nodes[name].nodeValue = expected[name];

      // Coherent before the page can repaint, not only after the next pass.
      await Promise.resolve();
      assert.equal(nodes.block.textContent, current);

      await page.wait(1000);
      assert.equal(nodes.block.textContent.trim(), `[FI] ${current.trim()}`);
      assert.equal(page.requests.length, 2);

      page.send("restoreOriginals");
      assert.equal(nodes.block.textContent, current);
    });
  }
});

test("replacing or removing an element inside a translated paragraph retranslates all of it", async (t) => {
  const page = openPage(t);
  const { block, strong } = emphasisParagraph(page);
  await page.translate();

  strong.textContent = "urgent";
  await page.wait(1000);
  assert.equal(block.textContent, "[FI] This is urgent news for everyone.");

  strong.remove();
  await page.wait(1000);
  assert.equal(block.textContent, "[FI] This is  news for everyone.");
  page.send("restoreOriginals");
  assert.equal(block.textContent, "This is  news for everyone.");
});

test("a paragraph with a link is retranslated around the link", async (t) => {
  const page = openPage(t);
  const { before, link, after, block } = linkParagraph(page);
  await page.translate();
  assert.deepEqual([before.nodeValue, link.nodeValue, after.nodeValue], ["[FI] Chair ", "Mirva Saukkola", " said hello."]);

  link.nodeValue = "Terhi Wilska";
  await page.wait(1000);
  assert.deepEqual([before.nodeValue, link.nodeValue, after.nodeValue], ["[FI] Chair ", "Terhi Wilska", " said hello."]);
  assert.equal(page.requests.at(-1), "Chair Terhi Wilska said hello.");

  after.nodeValue = " waved.";
  await page.wait(1000);
  assert.equal(page.requests.at(-1), "Chair Terhi Wilska waved.");
  page.send("restoreOriginals");
  assert.equal(block.textContent, "Chair Terhi Wilska waved.");
});

test("a flattened link paragraph gets its link text back when the site changes it", async (t) => {
  let anchored = false;
  const page = openPage(t, { translate: (text) => anchored ? `[FI] ${text}` : "The chair said hello." });
  const { link, after, block } = linkParagraph(page);
  await page.translate();
  assert.equal(link.nodeValue, "");
  assert.equal(block.textContent, "The chair said hello.");

  anchored = true;
  after.nodeValue = " waved.";
  await page.wait(1000);
  assert.equal(link.nodeValue, "Mirva Saukkola");
  assert.equal(block.textContent, "[FI] Chair Mirva Saukkola waved.");
});

test("the display toggle keeps site edits, whichever version is showing", async (t) => {
  const page = openPage(t);
  const single = page.text("Old headline");
  page.add("p", single);
  const { bold, block } = emphasisParagraph(page);
  await page.translate();

  // Edited and toggled before anything else could react.
  single.nodeValue = "New headline";
  page.click(".toggle-display");
  assert.equal(single.nodeValue, "New headline");
  assert.equal(block.textContent, "This is important news for everyone.");

  // Edited while viewing originals: translated in the background, not shown.
  bold.nodeValue = "urgent";
  await page.wait(1000);
  assert.equal(single.nodeValue, "New headline");
  assert.equal(block.textContent, "This is urgent news for everyone.");
  assert.equal(page.requests.at(-1), "This is urgent news for everyone.");

  page.click(".toggle-display");
  assert.equal(single.nodeValue, "[FI] New headline");
  assert.equal(block.textContent, "[FI] This is urgent news for everyone.");
  page.click(".toggle-display");
  assert.equal(single.nodeValue, "New headline");
  assert.equal(block.textContent, "This is urgent news for everyone.");
  page.send("restoreOriginals");
  assert.equal(block.textContent, "This is urgent news for everyone.");
});

test("an edited paragraph stays coherent while paused and is translated on resume", async (t) => {
  const page = openPage(t);
  const { bold, block } = emphasisParagraph(page);
  await page.translate();
  page.send("pauseScrollTranslation");

  bold.nodeValue = "urgent";
  await page.wait(1000);
  assert.equal(block.textContent, "This is urgent news for everyone.");
  assert.equal(page.requests.length, 1);

  page.send("resumeScrollTranslation");
  await page.wait(1000);
  assert.equal(block.textContent, "[FI] This is urgent news for everyone.");
});

test("Polylens's own writes cause no further requests", async (t) => {
  const page = openPage(t);
  const single = page.text("Headline");
  page.add("p", single);
  const { block } = emphasisParagraph(page);
  const link = linkParagraph(page);
  await page.translate();
  await page.wait(5000);
  for (let i = 0; i < 4; i += 1) {
    page.click(".toggle-display");
    await page.wait(1000);
  }
  assert.equal(page.requests.length, 3);
  assert.equal(single.nodeValue, "[FI] Headline");
  assert.equal(block.textContent, "[FI] This is important news for everyone.");
  assert.equal(link.block.textContent, "[FI] Chair Mirva Saukkola said hello.");
});

test("a clock stops being sent for translation, then is translated once it stands still", async (t) => {
  // The ways a page updates a clock, alone and inside a paragraph, and with an
  // answer that arrives after the next tick.
  const cases = {
    "same text node": { build: (page) => {
      const node = page.text("Time 0");
      page.add("p", node);
      return (value) => { node.nodeValue = value; };
    } },
    "textContent": { build: (page) => {
      const clock = page.add("p", page.text("Time 0"));
      return (value) => { clock.textContent = value; };
    } },
    "inside a paragraph": { build: (page) => {
      const time = page.element("span", page.text("Time 0"));
      page.add("p", time, page.text(" in Helsinki"));
      return (value) => { time.textContent = value; };
    } },
    "old node parked in a hidden container": { build: (page) => {
      const clock = page.add("p", page.text("Time 0"));
      const parked = page.element("div");
      parked.style.display = "none";
      page.root.append(parked);
      return (value) => {
        parked.append(...clock.childNodes);
        clock.append(page.text(value));
      };
    } },
    "every inline child replaced": { build: (page) => {
      const clock = page.add("p", page.element("span", page.text("Time 0")), page.element("em", page.text(" in Helsinki")));
      return (value) => clock.replaceChildren(
        page.element("span", page.text(value)),
        page.element("em", page.text(" in Helsinki"))
      );
    } },
    "only links, all replaced": { build: (page) => {
      // Translated one by one, because there is no text around the links.
      const clock = page.add("p", page.element("a", page.text("Time 0")));
      return (value) => clock.replaceChildren(page.element("a", page.text(value)));
    } },
    "element replaced inside a paragraph": { build: (page) => {
      const slot = page.element("span", page.element("b", page.text("Time 0")));
      page.add("p", slot, page.text(" in Helsinki"));
      return (value) => { slot.replaceChildren(page.element("b", page.text(value))); };
    } }
  };
  for (const [name, { build }] of Object.entries(cases)) {
    for (const latency of [0, 1500]) {
      await t.test(`${name}, ${latency} ms latency`, async (t) => {
        const page = openPage(t, { latency });
        const setTime = build(page);
        await page.translate();
        for (let second = 1; second <= 120; second += 1) {
          setTime(`Time ${second}`);
          await page.wait(1000);
        }
        assert.ok(page.requests.length <= 7, `${page.requests.length} requests`);
        const shown = page.body.textContent;
        assert.match(shown, /^Time 120( in Helsinki)?$/);

        await page.wait(125_000);
        assert.equal(page.body.textContent, `[FI] ${shown}`);
        assert.ok(page.requests.length <= 8, `${page.requests.length} requests`);
      });
    }
  }
});

test("asking for translation again does not wait for a clock to settle", async (t) => {
  const page = openPage(t);
  const node = page.text("Time 0");
  page.add("p", node);
  await page.translate();
  for (let second = 1; second <= 10; second += 1) {
    node.nodeValue = `Time ${second}`;
    await page.wait(1000);
  }
  assert.equal(node.nodeValue, "Time 10");
  await page.translate();
  assert.equal(node.nodeValue, "[FI] Time 10");
});

test("text that alternates between known values is served from the cache", async (t) => {
  const page = openPage(t);
  const node = page.text("Follow");
  page.add("p", node);
  await page.translate();
  for (let i = 1; i <= 20; i += 1) {
    const value = i % 2 ? "Following" : "Follow";
    node.nodeValue = value;
    await page.wait(1000);
    assert.equal(node.nodeValue, `[FI] ${value}`);
  }
  assert.deepEqual(page.requests, ["Follow", "Following"]);
});

test("a site that keeps undoing the translation is not fought", async (t) => {
  const page = openPage(t);
  const node = page.text("Managed text");
  page.add("p", node);
  await page.translate();
  let undone = 0;
  for (let i = 0; i < 1200; i += 1) {
    if (node.nodeValue !== "Managed text") {
      node.nodeValue = "Managed text";
      undone += 1;
    }
    await page.wait(500);
  }
  assert.equal(page.requests.length, 1);
  assert.ok(undone <= 15, `${undone} rewrites in ten minutes`);
});

test("a clock is bounded wherever it sits in a block that is rewritten", async (t) => {
  // The other content is replaced too, but never changes. Each case has the
  // clock in a segment of its own, collected after another one of its block.
  const cases = {
    "between links": (page, value) => [
      page.element("a", page.text("Local time")),
      page.element("a", page.text(value))
    ],
    "around a nested block": (page, value) => [
      page.element("span", page.text("Local time")),
      page.element("p", page.text("-")),
      page.element("span", page.text(value))
    ]
  };
  for (const [name, content] of Object.entries(cases)) {
    for (const latency of [0, 1500]) {
      await t.test(`${name}, ${latency} ms latency`, async (t) => {
        const page = openPage(t, { latency });
        const block = page.add("div", ...content(page, "Time 0"));
        await page.translate();
        for (let second = 1; second <= 120; second += 1) {
          block.replaceChildren(...content(page, `Time ${second}`));
          await page.wait(1000);
        }
        const clockRequests = page.requests.filter((text) => text.startsWith("Time"));
        assert.ok(clockRequests.length <= 7, `${clockRequests.length} requests`);
        await page.wait(125_000);
        assert.match(block.textContent, /\[FI\] Local time.*\[FI\] Time 120$/);
      });
    }
  }
});

test("text added to a block does not count as an edit of it", async (t) => {
  const page = openPage(t);
  const log = page.add("div", page.element("span", page.text("Message 0")));
  await page.translate();
  for (let i = 1; i <= 20; i += 1) {
    log.append(page.element("span", page.text(`Message ${i}`)));
    await page.wait(1000);
    assert.ok(log.textContent.endsWith(`[FI] Message ${i}`), log.textContent);
  }
});

test("moving part of a paragraph translates both parts where they now are", async (t) => {
  for (const latency of [0, 2000]) {
    await t.test(latency ? "while the request is running" : "after translation", async (t) => {
      const page = openPage(t, { latency });
      const bold = page.element("b", page.text("sports news"));
      const from = page.add("p", page.text("Latest "), bold);
      const to = page.add("p");
      page.send("startTranslateVisiblePage");
      await page.wait(1000);

      to.append(bold);
      await Promise.resolve();
      assert.deepEqual([from.textContent, to.textContent], ["Latest ", "sports news"]);
      await page.wait(latency * 2 + 1000);
      assert.deepEqual([from.textContent, to.textContent], ["[FI] Latest ", "[FI] sports news"]);

      page.send("restoreOriginals");
      assert.deepEqual([from.textContent, to.textContent], ["Latest ", "sports news"]);
    });
  }
});

test("reordering a paragraph translates it in the new order", async (t) => {
  const page = openPage(t);
  const { block, strong } = emphasisParagraph(page);
  await page.translate();
  block.append(strong);
  await page.wait(1000);
  assert.equal(block.textContent.trim(), "[FI] This is  news for everyone.important");
  page.send("restoreOriginals");
  assert.equal(block.textContent, "This is  news for everyone.important");
});

test("moving or re-inserting a whole paragraph keeps its translation", async (t) => {
  for (const latency of [0, 2000]) {
    await t.test(latency ? "while the request is running" : "after translation", async (t) => {
      const page = openPage(t, { latency });
      const { block } = emphasisParagraph(page);
      const link = linkParagraph(page);
      const elsewhere = page.add("div");
      page.send("startTranslateVisiblePage");
      await page.wait(1000);

      elsewhere.append(link.block, block);
      await page.wait(500);
      block.remove();
      await page.wait(500);
      page.body.append(block);
      await page.wait(latency + 1000);
      assert.equal(block.textContent, "[FI] This is important news for everyone.");
      assert.equal(link.block.textContent, "[FI] Chair Mirva Saukkola said hello.");
      assert.equal(page.requests.length, 2);

      page.send("restoreOriginals");
      assert.equal(block.textContent, "This is important news for everyone.");
      assert.equal(link.block.textContent, "Chair Mirva Saukkola said hello.");
    });
  }
});

test("Restore reaches a paragraph that is off the page", async (t) => {
  const page = openPage(t);
  const { block } = emphasisParagraph(page);
  await page.translate();
  block.remove();
  await page.wait(1000);
  page.send("restoreOriginals");
  page.body.append(block);
  assert.equal(block.textContent, "This is important news for everyone.");
});

test("pausing or restoring drops the timer that waits for text to settle", async (t) => {
  for (const message of ["pauseScrollTranslation", "restoreOriginals"]) {
    await t.test(message, async (t) => {
      const page = openPage(t);
      const node = page.text("Time 0");
      page.add("p", node);
      await page.translate();
      for (let second = 1; second <= 10; second += 1) {
        node.nodeValue = `Time ${second}`;
        await page.wait(1000);
      }
      assert.equal(page.settleTimers.size, 1);
      page.send(message);
      assert.equal(page.settleTimers.size, 0);
    });
  }
});

test("normalize() does not cost a translated paragraph its words", async (t) => {
  for (const build of [emphasisParagraph, linkParagraph]) {
    await t.test(build.name, async (t) => {
      // Without the name in the answer, the link's text is blanked as well.
      const page = openPage(t, { translate: () => "Translated sentence." });
      const { block } = build(page);
      await page.translate();
      block.normalize();
      await page.wait(1000);
      assert.equal(block.textContent, "Translated sentence.");
      assert.equal(page.requests.length, 1);

      // Text appended afterwards is still translated on its own.
      block.append(page.text(" More."));
      await page.wait(1000);
      assert.equal(block.textContent, "Translated sentence. Translated sentence.");
      assert.equal(page.requests.at(-1), "More.");
    });
  }
});

test("text the site removes or replaces is not kept as if it were normalized away", async (t) => {
  // The emphasis comes last, so nothing translated follows it.
  const cases = {
    "element removed": [(page, bold) => bold.remove(), "Latest "],
    "text replaced": [(page, bold) => { bold.textContent = "weather"; }, "Latest weather"],
    "emptied, then filled": [(page, bold) => {
      bold.replaceChildren();
      bold.append(page.text("weather"));
    }, "Latest weather"],
    "emptied, then filled later": [async (page, bold) => {
      bold.replaceChildren();
      await page.wait(1000);
      bold.append(page.text("weather"));
    }, "Latest weather"],
    "emptied, then removed later": [async (page, bold) => {
      bold.replaceChildren();
      await page.wait(1000);
      bold.remove();
    }, "Latest "]
  };
  for (const [name, [change, expected]] of Object.entries(cases)) {
    await t.test(name, async (t) => {
      const page = openPage(t);
      const bold = page.element("b", page.text("sports news"));
      const block = page.add("p", page.text("Latest "), bold);
      await page.translate();
      await change(page, bold);
      await page.wait(1000);
      assert.equal(block.textContent, `[FI] ${expected}`);
      page.send("restoreOriginals");
      assert.equal(block.textContent, expected);
    });
  }
});

test("Restore does not bring back text the site emptied", async (t) => {
  const page = openPage(t);
  const { block, strong } = emphasisParagraph(page);
  await page.translate();
  strong.replaceChildren();
  await page.wait(1000);
  page.send("restoreOriginals");
  assert.equal(block.textContent, "This is  news for everyone.");
});

test("text inserted inside a paragraph is translated in its place", async (t) => {
  for (const latency of [0, 2000]) {
    for (const build of [emphasisParagraph, linkParagraph]) {
      await t.test(`${build.name}, ${latency} ms latency`, async (t) => {
        const page = openPage(t, { latency });
        const { block } = build(page);
        page.send("startTranslateVisiblePage");
        await page.wait(1000);

        block.insertBefore(block.childNodes[1], page.element("i", page.text("really ")));
        const current = build === linkParagraph
          ? "Chair really Mirva Saukkola said hello."
          : "This is really important news for everyone.";
        await page.wait(latency * 2 + 1000);
        assert.equal(block.textContent, `[FI] ${current}`);
        assert.equal(page.requests.length, 2);

        page.send("restoreOriginals");
        assert.equal(block.textContent, current);
      });
    }
  }
});

test("text added around a paragraph, or that is never translated, leaves it alone", async (t) => {
  const page = openPage(t);
  const code = page.element("code", page.text("npm"));
  const block = page.add("p", page.text("Run "), code, page.text(" in the folder."));
  await page.translate();
  assert.equal(page.requests.length, 1);
  const translated = block.textContent;

  code.textContent = "yarn";
  block.insertBefore(code, page.element("code", page.text("sudo ")));
  await page.wait(1000);
  assert.equal(page.requests.length, 1);
  assert.equal(block.textContent, translated.replace("npm", "sudo yarn"));

  block.append(page.text(" Then wait."));
  await page.wait(1000);
  block.insertBefore(block.childNodes[0], page.text("Note: "));
  await page.wait(1000);
  assert.deepEqual(page.requests.slice(1), ["Then wait.", "Note:"]);
});

test("a paragraph taken apart off the page is corrected while paused", async (t) => {
  const page = openPage(t);
  const bold = page.element("b", page.text("sports news"));
  const first = page.text("Latest ");
  const block = page.add("p", first, bold);
  const [one, two] = [page.add("p"), page.add("p")];
  await page.translate();
  page.send("pauseScrollTranslation");
  block.remove();
  await page.wait(100);
  one.append(first);
  two.append(bold);
  await Promise.resolve();
  assert.deepEqual([one.textContent, two.textContent], ["Latest ", "sports news"]);
});

test("the cost of appending to a block does not grow with the block", async (t) => {
  const row = (page, i) => page.element("span", page.text(`Row ${i} ${"of the transcript ".repeat(6)}`));
  const blocks = {
    "every row its own segment": () => [],
    // A link makes the whole block one segment, however long it is.
    "one segment": (page) => [page.text("Full "), page.element("a", page.text("Transcript"))]
  };
  const visitsPerAppend = async (t, start, size, translatedRows) => {
    const page = openPage(t);
    const rows = Array.from({ length: size }, (_, i) => row(page, i));
    const block = page.add("div", ...start(page), ...rows.slice(0, translatedRows));
    await page.translate();
    page.send("pauseScrollTranslation");
    block.append(...rows.slice(translatedRows));
    await Promise.resolve();

    page.visits = 0;
    for (let i = 0; i < 10; i += 1) {
      block.append(row(page, size + i));
      await Promise.resolve();
    }
    assert.match(block.textContent, /^\[FI\] /);
    t.mock.timers.reset();
    return page.visits / 10;
  };
  for (const [name, start] of Object.entries(blocks)) {
    for (const untranslated of [0, 80]) {
      await t.test(`${name}, ${untranslated} rows not translated yet`, async (t) => {
        const small = await visitsPerAppend(t, start, 100, 100 - untranslated);
        const large = await visitsPerAppend(t, start, 400, 400 - untranslated);
        assert.equal(large, small);
        assert.ok(large < 50, `${large} text nodes visited`);
      });
    }
  }
});

test("text far inside a long gap of a paragraph is still found by the next pass", async (t) => {
  const page = openPage(t);
  const tokens = Array.from({ length: 60 }, (_, i) => page.text(`token${i} `));
  const code = page.element("code", ...tokens);
  const after = page.text(" to start.");
  const middle = page.element("span", code, page.element("code", ...Array.from({ length: 60 }, () => page.text("x"))));
  const block = page.add("p", page.text("Run "), middle, after);
  await page.translate();
  middle.insertBefore(middle.childNodes[1], page.text("twice "));
  await page.wait(1000);
  assert.equal(page.requests.at(-1), "Run twice  to start.");
  page.send("restoreOriginals");
  assert.equal(block.childNodes[0].nodeValue + after.nodeValue, "Run  to start.");
});

test("several pieces inserted at once release the paragraph around them", async (t) => {
  // The emphasis is a translated paragraph of its own that moves in whole.
  const page = openPage(t);
  const { block } = emphasisParagraph(page);
  const other = page.add("p", page.element("i", page.text("one ")), page.element("i", page.text("two ")));
  await page.translate();
  page.send("pauseScrollTranslation");
  block.insertBefore(block.childNodes[1], ...other.childNodes.slice(), page.element("i", page.text("three ")));
  await Promise.resolve();
  assert.ok(block.textContent.startsWith("This is "), block.textContent);
  page.send("resumeScrollTranslation");
  await page.wait(1000);
  page.send("restoreOriginals");
  assert.equal(block.textContent, "This is one two three important news for everyone.");
});

test("a blank placeholder that gets text later is translated in its place", async (t) => {
  for (const latency of [0, 2000]) {
    await t.test(latency ? "while the request is running" : "after translation", async (t) => {
      const page = openPage(t, { latency });
      const placeholder = page.text(" ");
      const block = page.add("p", page.text("Before this sentence"), page.element("b", placeholder), page.text("comes to an end."));
      page.send("startTranslateVisiblePage");
      await page.wait(1000);

      placeholder.nodeValue = " something special ";
      await Promise.resolve();
      assert.equal(block.textContent, "Before this sentence something special comes to an end.");
      await page.wait(latency * 2 + 1000);
      assert.equal(block.textContent, "[FI] Before this sentence something special comes to an end.");
      assert.equal(page.requests.length, 2);
      page.send("restoreOriginals");
      assert.equal(block.textContent, "Before this sentence something special comes to an end.");
    });
  }
});

test("starting again while originals are shown brings the translation back", async (t) => {
  for (const message of ["startTranslateVisiblePage", "resumeScrollTranslation"]) {
    await t.test(message, async (t) => {
      const page = openPage(t);
      const single = page.text("Headline");
      page.add("p", single);
      const { block, bold } = emphasisParagraph(page);
      await page.translate();
      page.click(".toggle-display");
      assert.equal(single.nodeValue, "Headline");

      // An edit nothing has reacted to yet must survive the switch.
      bold.nodeValue = "urgent";
      page.send(message);
      assert.equal(single.nodeValue, "[FI] Headline");
      assert.equal(block.textContent, "This is urgent news for everyone.");
      await page.wait(1000);
      assert.equal(block.textContent, "[FI] This is urgent news for everyone.");
      assert.equal(page.requests.length, 3);

      page.click(".toggle-display");
      assert.equal(single.nodeValue, "Headline");
    });
  }
});
