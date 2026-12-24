(() => {
  if (globalThis.__polylensContentLoaded) {
    return;
  }
  globalThis.__polylensContentLoaded = true;

  // Matched to the native TranslationBatcher (25 segments / 64 KiB) so each
  // translateBatch maps to exactly one provider HTTP request. This keeps the
  // native-message timeout coordinated with the per-request timeout instead of
  // having one message fan out into several sequential calls. See
  // AppConstants.translationRequestTimeout / NATIVE_MESSAGE_TIMEOUT_MS.
  const MAX_TEXTS_PER_REQUEST = 25;
  const MAX_REQUEST_BYTES = 64 * 1024;
  // The first chunk of a pass is kept small so the first translated paragraph
  // paints after a short request instead of waiting on a full 25-segment one.
  const FIRST_CHUNK_MAX_TEXTS = 5;
  // Chunks are independent provider requests, so a few run in parallel (see
  // translateVisible). Two keeps the speedup without hammering provider rate
  // limits; the native TranslationRetry backs off any 429 that slips through.
  // Overridable without a rebuild via
  // browser.storage.local.set({ translateConcurrency: 1 }) — rebuilds
  // themselves wedge Safari's native channel, so the diagnostic lever for
  // "does overlapping native messaging cause the wedge?" must not require one.
  const TRANSLATE_CONCURRENCY = 2;
  // Local deadlines for messages whose protective timeouts live inside the
  // background service worker. If Safari kills that worker while a message
  // pends, the promise never settles and those watchdogs die with it — without
  // a content-side bound the pass freezes at "Translating…" forever and
  // `translating` is never released. Must stay above the background's
  // NATIVE_MESSAGE_TIMEOUT_MS (75s) so it only fires when the worker is
  // genuinely gone, never while a slow provider call is still being timed.
  const CHUNK_DEADLINE_MS = 80_000;
  // The persisted-cache preload is best-effort: a wedged worker should cost a
  // pass at most this much head start, not freeze it at "Finding text…".
  const CACHE_LOAD_DEADLINE_MS = 5_000;
  const WORKER_UNREACHABLE_MESSAGE =
    "Safari can't reach the Polylens extension. Quit Safari completely and reopen it.";
  // Fraction of the viewport height accepted above/below the visible area so
  // scroll translation requests text shortly before the user reaches it.
  const VIEWPORT_LOOKAHEAD_FACTOR = 0.5;
  const SCROLL_DEBOUNCE_MS = 450;
  // Failed calls report no usage, although the provider may have billed them, so
  // the token limit can't stop a page from retrying forever. Only these errors
  // may clear up on their own; any other waits for the user to retry. The native
  // TranslationRetry has already retried them within the request.
  const TRANSIENT_ERROR_CODES = new Set([
    "networkFailure",
    "providerUnavailable",
    "rateLimited",
    "nativeMessagingFailed"
  ]);
  // One entry per automatic retry in a row, in case the page or a scroll asks
  // for one. After the last, the user has to retry.
  const AUTO_RETRY_BACKOFF_MS = [5_000, 30_000];
  // Failed passes allowed in all until the user acts or moves to another page.
  // Successful passes don't refill it, or a page alternating the two could go on
  // forever. Enough for a long read on a poor connection.
  const FAILED_PASS_BUDGET = 10;
  // How often a text is sent in all if successful answers keep leaving it out or
  // empty. After that it stays in its own language.
  const MAX_UNANSWERED_REQUESTS = 3;
  // How the native clients report an answer with nothing usable in it.
  const NOTHING_USABLE_CODES = new Set(["malformedStructuredOutput", "invalidResponse"]);
  const INDICATOR_COLLAPSE_MS = 3000;
  // Longer when the user opened the bar: they need time to pick a control.
  const INDICATOR_REOPENED_COLLAPSE_MS = 8000;
  // A place on the page the site keeps rewriting (a clock, a live counter) is
  // retranslated right away this many times. After that its text must stay put
  // for a while first, and the wait doubles with every further edit.
  const SITE_EDITS_BEFORE_WAIT = 5;
  const SITE_EDIT_WAIT_MS = 5_000;
  const SITE_EDIT_MAX_WAIT_MS = 120_000;
  // How many text nodes to look past for the paragraph around newly added text.
  // Whatever lies further away is left to the next pass.
  const BORDER_SEARCH_LIMIT = 20;
  const MAX_CACHE_ENTRIES = 2000;
  const ARTICLE_TEXT_THRESHOLD = 500;
  const INDICATOR_HOST_ID = "__polylensTranslationIndicator";
  const FILAMENT_HOST_ID = "__polylensProgressFilament";
  const VISUALS_STYLE_ID = "__polylensVisualStyles";
  const FLASH_TIER_DURATIONS = [220, 260, 340];
  const SKIPPED_TAGS = new Set([
    "SCRIPT",
    "STYLE",
    "NOSCRIPT",
    "TEXTAREA",
    "INPUT",
    "SELECT",
    "OPTION",
    "CODE",
    "PRE",
    "KBD",
    "SAMP",
    "SVG",
    "CANVAS"
  ]);

  const encoder = new TextEncoder();
  let nextId = 1;
  let enabled = false;
  let paused = false;
  // True only when the pause came from pauseForPageDismissal (tab hidden,
  // pagehide) rather than a user choice — only those resume automatically.
  let pausedByDismissal = false;
  // Set when the user explicitly resumes past the same-language skip; cleared
  // on session reset so a new page re-checks.
  let languageSkipOverridden = false;
  let translating = false;
  // The pass that owns the page, or null. A pass that finds another value here
  // after an await is obsolete and must not touch the page, cache, or run state.
  let activeRun = null;
  let rerunAfterTranslation = false;
  let scrollTimer = null;
  let settleTimer = null;
  let targetLang = "EN-US";
  let scrollTranslationEnabled = true;
  let articleDetectionEnabled = true;
  let sessionId = createSessionId();
  let sessionURL = pageURL();
  // A trusted click or Enter since the page last got a full token allowance.
  let userInputSinceAllowance = false;
  let sessionUsage = emptyUsage();
  let articleScopeRoot = null;
  let articleScopeResolved = false;
  let indicatorHost = null;
  let indicatorText = null;
  let indicatorPauseButton = null;
  let indicatorToggleButton = null;
  let indicatorCancelButton = null;
  let indicatorElement = null;
  let indicatorState = "working";
  let indicatorHideTimer = null;
  let indicatorLauncher = null;
  // Once a pass is done the bar shrinks to a small launcher button so it stops
  // covering the page; it opens again when tapped or when it has something the
  // user must act on (see showIndicator).
  let indicatorCollapsed = false;
  let indicatorCollapseTimer = null;
  // The error/pause text the user hid, so the next scroll pass failing the same
  // way doesn't reopen the bar.
  let dismissedMessage = null;
  // The last pass ended in an error. Kept apart from indicatorState, which any
  // later message overwrites, so the popup can offer "Try Again".
  let lastPassFailed = false;
  // Failed passes in a row, and when the next automatic pass may run. Infinity
  // means not until the user retries.
  let failedPasses = 0;
  let failedPassesLeft = FAILED_PASS_BUDGET;
  let nextAutoPassAt = 0;
  // The user's start that is waiting for its animation frames, or null. It covers
  // the whole page, so automatic passes stand down for it.
  let waitingStart = null;
  let limitReached = false;
  let translationCancelled = false;
  let showingOriginals = false;
  let filamentHost = null;
  let filamentFill = null;
  let filamentHideTimer = null;
  let chunksTotal = 0;
  let chunksDone = 0;
  let flashHighlights = null;
  let pendingHighlights = null;
  let inFlightRanges = [];
  let pendingPulseTimer = null;
  let pendingPulseIndex = 0;
  let pendingPulseDirection = 1;
  const PENDING_PULSE_ALPHAS = [0.035, 0.06, 0.09, 0.12, 0.155, 0.19, 0.22];
  const PENDING_PULSE_STEP_MS = 90;
  let flashSupported = typeof CSS !== "undefined" && typeof CSS.highlights?.set === "function" && typeof Highlight === "function";
  const reducedMotionQuery = typeof matchMedia === "function" ? matchMedia("(prefers-reduced-motion: reduce)") : null;

  const originalTextByNode = new WeakMap();
  const translatedTextByNode = new WeakMap();
  // What Polylens itself last left in a translated node. Any other value means
  // the site has changed the text since.
  const writtenTextByNode = new WeakMap();
  // The segment a translated node was part of, with all its other nodes.
  const unitByNode = new WeakMap();
  // Blanked nodes taken out of their element with nothing put in their place,
  // and that element. See isBrokenUp.
  const emptiedParentByNode = new WeakMap();
  // How often the site has rewritten a piece of text: one record per collected
  // segment, shared by its nodes. A block also lists the records of its segments,
  // so text that replaces lost nodes carries on their count. See trackSiteEdits.
  let siteEditsByNode = new WeakMap();
  let siteEditsByBlock = new WeakMap();
  const idByNode = new WeakMap();
  const nodeById = new Map();
  const translatedNodeIds = new Set();
  const pendingNodeIds = new Set();
  const translationCache = new Map();
  // Successful requests that came back without this text, by cache key.
  const unansweredRequests = new Map();
  let persistedCacheLoaded = false;
  let persistedCacheLoad = null;

  // storage.local is served by the browser itself, not the service worker, so
  // this read works even when the worker is wedged. Out-of-range or missing
  // values keep the default.
  let translateConcurrency = TRANSLATE_CONCURRENCY;
  try {
    browser.storage?.local?.get?.("translateConcurrency")
      .then((stored) => {
        const value = Number(stored?.translateConcurrency);
        if (Number.isInteger(value) && value >= 1 && value <= 4) {
          translateConcurrency = value;
        }
      })
      .catch(() => {});
  } catch {
    // storage unavailable (tests, old Safari) — keep the default.
  }

  // Race a runtime.sendMessage against a local deadline. Rejection leaves the
  // underlying promise pending, which is the point: it never settles when the
  // worker is dead, and a late answer from a recovered worker is stale anyway.
  function sendMessageWithDeadline(message, ms) {
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        const error = new Error(WORKER_UNREACHABLE_MESSAGE);
        error.code = "workerUnreachable";
        reject(error);
      }, ms);
      browser.runtime.sendMessage(message).then(
        (response) => {
          clearTimeout(timer);
          resolve(response);
        },
        (error) => {
          clearTimeout(timer);
          reject(error);
        }
      );
    });
  }

  function nodeId(node) {
    let id = idByNode.get(node);
    if (!id) {
      id = `seg-${nextId++}`;
      idByNode.set(node, id);
      nodeById.set(id, node);
    }
    return id;
  }

  function createSessionId() {
    return `${Date.now().toString(36)}-${Math.random().toString(36).slice(2)}`;
  }

  function emptyUsage() {
    return { inputTokens: 0, outputTokens: 0, totalTokens: 0 };
  }

  // An in-page anchor is the same page; `#/` and `#!` are hash-routed apps.
  function pageURL() {
    return location.href.replace(/#(?![/!]).*$/, "");
  }

  function resetSession() {
    sessionId = createSessionId();
    sessionURL = pageURL();
    sessionUsage = emptyUsage();
    userInputSinceAllowance = false;
    failedPassesLeft = FAILED_PASS_BUDGET;
    unansweredRequests.clear();
    limitReached = false;
    lastPassFailed = false;
    dismissedMessage = null;
    articleScopeRoot = null;
    articleScopeResolved = false;
    languageSkipOverridden = false;
    // Apps reuse text nodes from page to page, and a user who asks again wants
    // everything translated now, so earlier edits stop counting.
    siteEditsByNode = new WeakMap();
    siteEditsByBlock = new WeakMap();
    clearTimeout(settleTimer);
    translationCache.clear();
    // Re-arm the persisted-cache preload so an SPA navigation (same script,
    // new "page") pulls prior translations back into the fresh local cache.
    persistedCacheLoaded = false;
  }

  function resetSessionIfPageChanged() {
    if (sessionURL === pageURL()) {
      return;
    }
    if (userInputSinceAllowance) {
      resetSession();
      return;
    }
    // The page changed its URL by itself (infinite scroll, or a script after
    // more tokens): look for the article again, but keep the usage.
    sessionURL = pageURL();
    articleScopeRoot = null;
    articleScopeResolved = false;
  }

  function normalizeCacheText(text) {
    return text.trim().replace(/\s+/g, " ");
  }

  function cacheKey(text) {
    return [
      targetLang,
      normalizeCacheText(text)
    ].join("\u001f");
  }

  function cacheTranslation(key, translation) {
    if (!key || !translation) {
      return;
    }
    if (translationCache.has(key)) {
      translationCache.delete(key);
    }
    translationCache.set(key, translation);
    if (translationCache.size > MAX_CACHE_ENTRIES) {
      const oldestKey = translationCache.keys().next().value;
      translationCache.delete(oldestKey);
    }
  }

  function mergePersistedCache(entries) {
    for (const [key, text] of Object.entries(entries || {})) {
      if (typeof text === "string" && text && !translationCache.has(key)) {
        cacheTranslation(key, text);
      }
    }
  }

  // The local cache dies with the page; the background keeps a mirror in
  // storage.session (memory-only, never written to disk) so reloading an
  // article — or revisiting it later in the same browser session — reuses
  // prior translations instead of paying for them again. Lazy and
  // best-effort: a failed load just means translating without the head start.
  function ensurePersistedCacheLoaded() {
    if (persistedCacheLoaded) {
      return Promise.resolve();
    }
    if (!persistedCacheLoad) {
      const load = browser.runtime.sendMessage({ type: "loadTranslationCache" })
        .then((response) => {
          mergePersistedCache(response?.entries);
          persistedCacheLoaded = true;
        })
        .catch(() => {});
      // Bound the wait, not the load: if the worker answers after the
      // deadline the merge above still lands for later passes — this pass
      // just proceeds without the head start.
      persistedCacheLoad = Promise.race([
        load,
        new Promise((resolve) => setTimeout(resolve, CACHE_LOAD_DEADLINE_MS))
      ]).finally(() => {
        persistedCacheLoad = null;
      });
    }
    return persistedCacheLoad;
  }

  function writeNode(node, id, displayText) {
    translatedTextByNode.set(node, displayText);
    translatedNodeIds.add(id);
    if (showingOriginals) {
      // applySource has checked that the node still holds its original.
      writtenTextByNode.set(node, node.nodeValue);
      return;
    }
    setNodeText(node, displayText);
    flashTranslatedNode(node);
  }

  function setNodeText(node, value) {
    writtenTextByNode.set(node, value);
    if (node.nodeValue !== value) {
      node.nodeValue = value;
    }
  }

  function isEditedBySite(node) {
    return translatedNodeIds.has(idByNode.get(node)) &&
      node.nodeValue !== writtenTextByNode.get(node);
  }

  // The node's text as the site last set it, seen through Polylens's own writes.
  function siteText(node) {
    return translatedNodeIds.has(idByNode.get(node)) && !isEditedBySite(node)
      ? originalTextByNode.get(node)
      : node.nodeValue;
  }

  function blockOrRoot(node) {
    return nearestBlockAncestor(node) || node.getRootNode();
  }

  function textNodesIn(node) {
    return node.nodeType === Node.TEXT_NODE ? [node] : Array.from(node.childNodes).flatMap(textNodesIn);
  }

  // Every text node from the first to the last of these, in document order.
  function textNodesAcross(nodes) {
    const walker = document.createTreeWalker(blockOrRoot(nodes[0]), NodeFilter.SHOW_TEXT);
    const found = [nodes[0]];
    walker.currentNode = nodes[0];
    while (walker.currentNode !== nodes[nodes.length - 1] && walker.nextNode()) {
      found.push(walker.currentNode);
    }
    return found;
  }

  // The nodes of a segment no longer sit together in one block in the same
  // order: the site replaced, removed or moved part of a paragraph, or put new
  // text between its parts. Removing or moving all of it is fine.
  //
  // So is losing a node that Polylens blanked: `normalize()` removes those, and
  // giving up the paragraph would then lose their words. The site may also have
  // emptied that element on purpose, which looks the same. The translation stays
  // until new text appears there, and the node is never put back.
  function isBrokenUp(source) {
    const members = segmentHighlightNodes(source);
    const nodes = members.filter((node) => node.isConnected);
    if (nodes.length === 0) {
      return false;
    }
    const block = blockOrRoot(nodes[0]);
    const isNewText = (node) => node.nodeValue.trim() && !source.nearbyNodes.has(node) &&
      blockOrRoot(node) === block && !shouldSkipElement(node.parentElement);
    const isMissing = (node) => {
      const parent = emptiedParentByNode.get(node);
      return !parent?.isConnected || (parent !== block && textNodesIn(parent).some(isNewText));
    };
    return members.some((node) => (node.isConnected ? blockOrRoot(node) !== block : isMissing(node))) ||
      nodes.some((node, i) => i > 0 &&
        !(nodes[i - 1].compareDocumentPosition(node) & Node.DOCUMENT_POSITION_FOLLOWING)) ||
      textNodesAcross(nodes).some(isNewText);
  }

  // Drop a node's translation. The original goes back only if the node still
  // holds what Polylens wrote; otherwise the site's newer text stays.
  function forgetTranslation(node) {
    if (!translatedNodeIds.has(idByNode.get(node))) {
      return;
    }
    if (!isEditedBySite(node)) {
      setNodeText(node, originalTextByNode.get(node));
    }
    translatedTextByNode.delete(node);
    writtenTextByNode.delete(node);
    unitByNode.delete(node);
    translatedNodeIds.delete(idByNode.get(node));
  }

  // When the site changes one node of a translated paragraph, or takes the
  // paragraph apart, give up all of it: its other nodes (some deliberately blank)
  // get their originals back, so the page reads as the site means it to and the
  // next pass collects the current text where it now is.
  function releaseEditedNodes(nodes = Array.from(translatedNodeIds, (id) => nodeById.get(id))) {
    const checkedUnits = new Set();
    for (const node of nodes) {
      const unit = unitByNode.get(node);
      if (unit && (isEditedBySite(node) || (!checkedUnits.has(unit) && isBrokenUp(unit)))) {
        const edits = siteEditsByNode.get(node);
        if (edits) {
          edits.released = true;
        }
        segmentHighlightNodes(unit).forEach(forgetTranslation);
      }
      checkedUnits.add(unit);
    }
  }

  // The closest text node of the same block, in one direction, that belongs to a
  // translated segment or is new itself (and so does its own search from there).
  function borderingNode(node, direction, newNodes) {
    const block = blockOrRoot(node);
    const walker = document.createTreeWalker(block, NodeFilter.SHOW_TEXT);
    walker.currentNode = node;
    for (let i = 0; i < BORDER_SEARCH_LIMIT && walker[direction](); i += 1) {
      const found = walker.currentNode;
      if ((unitByNode.has(found) || newNodes.has(found)) && blockOrRoot(found) === block) {
        return found;
      }
    }
    return null;
  }

  // The text nodes whose paragraphs these mutation records may have changed. New
  // text only concerns the paragraph it landed in, so this looks at what borders
  // it: a transcript or feed can append to one huge block all the time.
  function textTouchedBy(records) {
    const touched = [];
    const newNodes = new Set();
    for (const { type, target, addedNodes, removedNodes } of records) {
      if (type === "characterData") {
        touched.push(target);
        // Possibly a blank placeholder that now has text.
        if (!unitByNode.has(target) && target.nodeValue.trim()) {
          newNodes.add(target);
        }
        continue;
      }
      for (const node of removedNodes) {
        if (addedNodes.length === 0 && !node.parentNode && node.nodeValue === "" && writtenTextByNode.get(node) === "") {
          emptiedParentByNode.set(node, target);
        } else {
          emptiedParentByNode.delete(node);
        }
        touched.push(node);
      }
      for (const node of Array.from(addedNodes).flatMap(textNodesIn)) {
        if (node.nodeValue.trim()) {
          newNodes.add(node);
        }
      }
    }
    for (const node of newNodes) {
      touched.push(node);
      // Next to the outer end of a segment is outside it; anywhere else is inside.
      const before = borderingNode(node, "previousNode", newNodes);
      if (before && before !== unitByNode.get(before)?.lastNode) {
        touched.push(before);
      }
      const after = borderingNode(node, "nextNode", newNodes);
      if (after && after !== unitByNode.get(after)?.firstNode) {
        touched.push(after);
      }
    }
    return touched.flatMap(textNodesIn);
  }

  function mostEdited(records) {
    return records.reduce((most, edits) => (most && most.count > edits.count ? most : edits), null);
  }

  // Called for every collected segment. Counts an edit when its nodes were last
  // seen with other text or had their translation released, and when it consists
  // of new nodes in a block that some have left: the block's element is what
  // stays when a site rewrites its content. `lostByBlock` lives for one pass, so
  // that all new segments of a block see the same loss.
  function trackSiteEdits(source, lostByBlock) {
    const nodes = segmentHighlightNodes(source);
    const block = blockOrRoot(nodes[0]);
    const known = siteEditsByBlock.get(block) || new Set();
    siteEditsByBlock.set(block, known);
    if (!lostByBlock.has(block)) {
      const lost = [...known].filter((edits) => edits.nodes.some(
        (node) => !node.isConnected || blockOrRoot(node) !== block
      ));
      lost.forEach((edits) => known.delete(edits));
      lostByBlock.set(block, mostEdited(lost));
      if (lost.length > 0) {
        known.add(mostEdited(lost));
      }
    }

    const own = mostEdited(nodes.map((node) => siteEditsByNode.get(node)).filter(Boolean));
    if (own && !own.released && own.text === source.text) {
      return own;
    }
    const previous = own || lostByBlock.get(block);
    const edits = { nodes, text: source.text, count: 0, changedAt: 0, reverted: false, released: false };
    if (previous) {
      // Text that stayed put this long is not live text; start over.
      const settled = !previous.reverted && Date.now() - previous.changedAt > SITE_EDIT_MAX_WAIT_MS;
      edits.count = settled ? 1 : previous.count + 1;
      edits.changedAt = Date.now();
      // Same text as before: the site undid the translation, and translating it
      // again would only continue the tug-of-war.
      edits.reverted = previous.text === source.text;
    }
    for (const node of nodes) {
      known.delete(siteEditsByNode.get(node));
      siteEditsByNode.set(node, edits);
    }
    known.add(edits);
    return edits;
  }

  // The time from which a segment may be translated. Text with a cached
  // translation costs nothing, so it only waits when the site keeps undoing it.
  function segmentReadyAt(edits, isCached) {
    if (edits.count <= SITE_EDITS_BEFORE_WAIT || (isCached && !edits.reverted)) {
      return 0;
    }
    const wait = SITE_EDIT_WAIT_MS * 2 ** (edits.count - SITE_EDITS_BEFORE_WAIT - 1);
    return edits.changedAt + Math.min(wait, SITE_EDIT_MAX_WAIT_MS);
  }

  // Distribute one translation across a block segment's member text nodes (see
  // buildBlockSegment). The whole paragraph is translated as a unit for context,
  // then the result is written into a single "receiver" body node while the
  // other members are blanked — so mid-sentence inline styling (e.g. a <b> word)
  // flattens into normal text, which is the accepted trade-off for coherent
  // output. A styled lead-in (first word / drop-cap letter) is the exception: it
  // keeps its own node so its styling survives.
  function applyBlockSegment(source, translatedText) {
    const { nodes, ids, leadMode, receiverIndex } = source.members;
    let leadDisplay = null;
    let receiverDisplay;

    if (leadMode) {
      let leadPart;
      let restPart;
      if (leadMode === "letter") {
        const chars = Array.from(translatedText);
        leadPart = chars.slice(0, 1).join("");
        restPart = chars.slice(1).join("");
      } else {
        const match = translatedText.match(/^(\s*)(\S+)(\s*)([\s\S]*)$/);
        if (match) {
          leadPart = match[2];
          restPart = `${match[3]}${match[4]}`;
        } else {
          leadPart = translatedText;
          restPart = "";
        }
      }
      leadDisplay = `${source.leading}${leadPart}`;
      receiverDisplay = `${restPart}${source.trailing}`;
    } else {
      receiverDisplay = `${source.leading}${translatedText}${source.trailing}`;
    }

    for (let i = 0; i < nodes.length; i += 1) {
      let display = "";
      if (leadMode && i === 0) {
        display = leadDisplay;
      } else if (i === receiverIndex) {
        display = receiverDisplay;
      }
      writeNode(nodes[i], ids[i], display);
    }
    return 1;
  }

  // Write one translated string into a run of text nodes: the bulk into the
  // receiver (longest direct-child node), the rest blanked. Used for the text
  // gaps around inline links in a template segment.
  function writeTextRun(nodes, str) {
    if (nodes.length === 1) {
      writeNode(nodes[0], nodeId(nodes[0]), str);
      return;
    }
    const receiver = pickReceiverIndex(nodes, 0);
    for (let i = 0; i < nodes.length; i += 1) {
      writeNode(nodes[i], nodeId(nodes[i]), i === receiver ? str : "");
    }
  }

  // Lowercased, whitespace-collapsed view of `text` plus a map from each
  // normalized index back to the original index. Anchor matching uses it to
  // tolerate the model echoing a name with different casing or odd whitespace
  // (an NBSP instead of a space is common) without losing exact positions in
  // the raw translation.
  function buildNormalizedIndex(text) {
    const chars = [];
    const map = [];
    let lastWasSpace = false;
    for (let i = 0; i < text.length; i += 1) {
      const ch = text[i];
      if (/\s/.test(ch)) {
        if (!lastWasSpace) {
          chars.push(" ");
          map.push(i);
          lastWasSpace = true;
        }
      } else {
        const lower = ch.toLowerCase();
        chars.push(lower.length === 1 ? lower : ch);
        map.push(i);
        lastWasSpace = false;
      }
    }
    return { text: chars.join(""), map };
  }

  // Apply a template segment (a paragraph that contains links/atoms — see
  // buildTemplateSegment). The whole, *natural* paragraph (atom text included) was
  // translated as one unit, so the model has full sentence context and produces
  // coherent output. Atom text is proper-noun-ish (linked names) so the model
  // echoes it verbatim; we locate each atom's text in the translation and write
  // the surrounding translated text back around the untouched atom elements, so
  // links keep their text and href. Inserting placeholder glyphs instead was
  // tried and rejected — it made the model treat each gap as its own clause.
  function applyTemplateSegment(source, translatedText) {
    const atomParts = source.members.parts.filter((part) => part.type === "atom");

    // Find each atom's text in order, matching in normalized space (case-folded,
    // whitespace-collapsed) and mapping the hit back to raw positions so the
    // surrounding slices stay exact. If a name still can't be located (the model
    // genuinely altered or dropped it), fall back rather than mis-split.
    const normalized = buildNormalizedIndex(translatedText);
    let scan = 0;
    for (const part of atomParts) {
      const needle = part.atomText ? buildNormalizedIndex(part.atomText).text : "";
      const at = needle ? normalized.text.indexOf(needle, scan) : -1;
      if (at < 0) {
        return applyTemplateFallback(source, translatedText);
      }
      part.position = normalized.map[at];
      part.end = normalized.map[at + needle.length - 1] + 1;
      scan = at + needle.length;
    }

    const parts = source.members.parts;
    let cursor = 0;
    for (let i = 0; i < parts.length; i += 1) {
      const part = parts[i];
      if (part.type === "atom") {
        cursor = part.end;
        continue;
      }
      const nextAtom = parts.slice(i + 1).find((p) => p.type === "atom");
      const end = nextAtom ? nextAtom.position : translatedText.length;
      writeTextRun(part.nodes, translatedText.slice(cursor, end));
      cursor = end;
    }

    // Free-text runs have been written. Now record the atom nodes as translated
    // — keeping their original nodeValue, since a successful template apply
    // deliberately leaves link text untouched (the link must read the same).
    // Deferring this to here (rather than buildTemplateSegment) means a failed
    // request leaves atom ids unmarked, so the retry re-collects the paragraph
    // and rebuilds the template segment instead of skipping its link nodes.
    for (const part of parts) {
      if (part.type !== "atom") continue;
      for (const node of part.nodes) {
        const id = nodeId(node);
        translatedTextByNode.set(node, node.nodeValue || "");
        writtenTextByNode.set(node, node.nodeValue || "");
        translatedNodeIds.add(id);
      }
    }
    return 1;
  }

  // Anchoring failed (the model altered/dropped a linked name). The translation
  // is still coherent and already contains the names as plain text, so flatten:
  // put it all in one node and blank the rest (links included, to avoid the names
  // appearing twice). Non-destructive and rare.
  function applyTemplateFallback(source, translatedText) {
    const nodes = source.members.parts.flatMap((part) => part.nodes);
    if (nodes.length === 0) {
      return 0;
    }
    writeTextRun(nodes, translatedText.trim());
    return 1;
  }

  function applySource(source, translatedText) {
    const nodes = segmentHighlightNodes(source);
    if (isBrokenUp(source) || nodes.some((node, i) => siteText(node) !== source.originals[i])) {
      // The site changed the paragraph while its translation was on the way.
      // Leave the new text alone and let a follow-up pass collect it.
      rerunAfterTranslation = true;
      return 0;
    }
    source.firstNode = nodes[0];
    source.lastNode = nodes[nodes.length - 1];
    nodes.forEach((node, i) => {
      originalTextByNode.set(node, source.originals[i]);
      unitByNode.set(node, source);
    });
    if (source.members.kind === "template") {
      return applyTemplateSegment(source, translatedText);
    }
    return applyBlockSegment(source, translatedText);
  }

  function segmentNodeIds(source) {
    return source.members.kind === "template" ? source.members.freeIds : source.members.ids;
  }

  function segmentHighlightNodes(source) {
    // For template (link-bearing) blocks, highlight the *whole* paragraph,
    // atom (link) text included. The block is the unit of work — and in the
    // applyTemplateFallback path the link text itself is rewritten/blanked —
    // so a patchy highlight that skipped links read as "it ignored that part".
    if (source.members.kind === "template") {
      return source.members.parts.flatMap((part) => part.nodes);
    }
    return source.members.nodes;
  }

  function visualStylesText() {
    return `
      ::highlight(polylens-flash-3) {
        background-color: rgba(147, 197, 253, 0.46);
      }
      ::highlight(polylens-flash-2) {
        background-color: rgba(147, 197, 253, 0.22);
      }
      ::highlight(polylens-flash-1) {
        background-color: rgba(147, 197, 253, 0.08);
      }
      ${PENDING_PULSE_ALPHAS.map((alpha, index) => `
      ::highlight(polylens-pending-${index}) {
        background-color: rgba(29, 78, 216, ${alpha});
      }`).join("")}
    `;
  }

  function ensureVisualStyles(root) {
    const scope = root || document;
    if (typeof scope.getElementById === "function" && scope.getElementById(VISUALS_STYLE_ID)) {
      return;
    }
    const target = scope === document ? (document.head || document.documentElement) : scope;
    if (!target) {
      return;
    }
    const style = document.createElement("style");
    style.id = VISUALS_STYLE_ID;
    style.textContent = visualStylesText();
    target.appendChild(style);
  }

  function ensureFlashHighlights() {
    if (!flashSupported || flashHighlights) {
      return flashHighlights;
    }
    try {
      const tiers = [new Highlight(), new Highlight(), new Highlight()];
      CSS.highlights.set("polylens-flash-1", tiers[0]);
      CSS.highlights.set("polylens-flash-2", tiers[1]);
      CSS.highlights.set("polylens-flash-3", tiers[2]);
      flashHighlights = tiers;
    } catch {
      flashSupported = false;
      flashHighlights = null;
    }
    return flashHighlights;
  }

  function flashTranslatedNode(node) {
    if (!flashSupported || reducedMotionQuery?.matches) {
      return;
    }
    if (!node.isConnected) {
      return;
    }
    ensureVisualStyles(node.getRootNode?.());
    const tiers = ensureFlashHighlights();
    if (!tiers) {
      return;
    }
    let range;
    try {
      range = document.createRange();
      range.selectNodeContents(node);
    } catch {
      return;
    }

    const promote = (from, to) => {
      try { tiers[from].delete(range); } catch {}
      if (to >= 0) {
        try { tiers[to].add(range); } catch {}
      }
    };

    try { tiers[2].add(range); } catch { return; }
    setTimeout(() => promote(2, 1), FLASH_TIER_DURATIONS[0]);
    setTimeout(() => promote(1, 0), FLASH_TIER_DURATIONS[0] + FLASH_TIER_DURATIONS[1]);
    setTimeout(() => promote(0, -1), FLASH_TIER_DURATIONS[0] + FLASH_TIER_DURATIONS[1] + FLASH_TIER_DURATIONS[2]);
  }

  function clearFlashHighlights() {
    if (!flashHighlights) {
      return;
    }
    for (const tier of flashHighlights) {
      try { tier.clear(); } catch {}
    }
  }

  function ensurePendingHighlights() {
    if (!flashSupported || pendingHighlights) {
      return pendingHighlights;
    }
    try {
      const tiers = PENDING_PULSE_ALPHAS.map(() => new Highlight());
      tiers.forEach((tier, index) => CSS.highlights.set(`polylens-pending-${index}`, tier));
      pendingHighlights = tiers;
    } catch {
      pendingHighlights = null;
    }
    return pendingHighlights;
  }

  function startPendingPulse() {
    stopPendingPulse();
    pendingPulseIndex = 0;
    pendingPulseDirection = 1;
    pendingPulseTimer = setInterval(() => {
      if (!pendingHighlights || inFlightRanges.length === 0) {
        stopPendingPulse();
        return;
      }
      const fromIdx = pendingPulseIndex;
      pendingPulseIndex += pendingPulseDirection;
      if (pendingPulseIndex >= pendingHighlights.length - 1) {
        pendingPulseIndex = pendingHighlights.length - 1;
        pendingPulseDirection = -1;
      } else if (pendingPulseIndex <= 0) {
        pendingPulseIndex = 0;
        pendingPulseDirection = 1;
      }
      const toIdx = pendingPulseIndex;
      if (toIdx === fromIdx) {
        return;
      }
      for (const range of inFlightRanges) {
        try { pendingHighlights[fromIdx].delete(range); } catch {}
        try { pendingHighlights[toIdx].add(range); } catch {}
      }
    }, PENDING_PULSE_STEP_MS);
  }

  function stopPendingPulse() {
    if (pendingPulseTimer) {
      clearInterval(pendingPulseTimer);
      pendingPulseTimer = null;
    }
  }

  // Returns the ranges added for this chunk so the caller can clear exactly
  // them — several chunks can be in flight at once, so the highlight state is
  // per-chunk, not global.
  function markChunkInFlight(chunk) {
    if (!flashSupported || reducedMotionQuery?.matches) {
      return null;
    }
    const tiers = ensurePendingHighlights();
    if (!tiers) {
      return null;
    }
    const ranges = [];
    for (const segment of chunk) {
      for (const node of segmentHighlightNodes(segment)) {
        if (!node || !node.isConnected) {
          continue;
        }
        ensureVisualStyles(node.getRootNode?.());
        try {
          const range = document.createRange();
          range.selectNodeContents(node);
          tiers[0].add(range);
          ranges.push(range);
          inFlightRanges.push(range);
        } catch {}
      }
    }
    if (inFlightRanges.length > 0 && !pendingPulseTimer) {
      startPendingPulse();
    }
    return ranges;
  }

  function clearChunkInFlight(ranges) {
    if (!ranges || ranges.length === 0) {
      return;
    }
    if (pendingHighlights) {
      for (const range of ranges) {
        for (const tier of pendingHighlights) {
          try { tier.delete(range); } catch {}
        }
      }
    }
    const cleared = new Set(ranges);
    inFlightRanges = inFlightRanges.filter((range) => !cleared.has(range));
    if (inFlightRanges.length === 0) {
      stopPendingPulse();
    }
  }

  function clearAllChunksInFlight() {
    stopPendingPulse();
    if (pendingHighlights) {
      for (const range of inFlightRanges) {
        for (const tier of pendingHighlights) {
          try { tier.delete(range); } catch {}
        }
      }
    }
    inFlightRanges = [];
  }

  function ensureFilament() {
    if (filamentHost && filamentFill) {
      return;
    }
    filamentHost = document.getElementById(FILAMENT_HOST_ID);
    if (!filamentHost) {
      filamentHost = document.createElement("div");
      filamentHost.id = FILAMENT_HOST_ID;
      filamentHost.style.cssText = [
        "all: initial",
        "position: fixed",
        "top: 0",
        "left: 0",
        "right: 0",
        "height: 2px",
        "z-index: 2147483646",
        "pointer-events: none",
        "overflow: hidden",
        "background: rgba(29, 78, 216, 0.08)"
      ].join(";");
      (document.documentElement || document.body).appendChild(filamentHost);
    }
    if (!filamentHost.shadowRoot) {
      const root = filamentHost.attachShadow({ mode: "open" });
      root.innerHTML = `
        <style>
          :host { all: initial; }
          .track {
            position: relative;
            height: 100%;
            width: 100%;
          }
          .fill {
            height: 100%;
            width: 0%;
            background: linear-gradient(90deg, #1D4ED8 0%, #3B82F6 55%, #93C5FD 100%);
            box-shadow: 0 0 10px rgba(147, 197, 253, 0.55), 0 0 2px rgba(29, 78, 216, 0.6);
            transition: width 380ms cubic-bezier(0.4, 0, 0.2, 1);
            transform-origin: left;
          }
          .fill.reduced { transition: none; }
          .tip {
            position: absolute;
            top: 0;
            bottom: 0;
            width: 28px;
            background: linear-gradient(90deg, transparent, rgba(255, 255, 255, 0.85));
            mix-blend-mode: screen;
            opacity: 0;
            transition: opacity 220ms ease, left 380ms cubic-bezier(0.4, 0, 0.2, 1);
            pointer-events: none;
          }
          :host([data-state="active"]) .tip { opacity: 1; }
          :host([data-state="done"]) .fill,
          :host([data-state="done"]) .tip {
            transition-duration: 600ms;
          }
          :host([hidden]) { display: none; }
        </style>
        <div class="track">
          <div class="fill" part="fill"></div>
          <div class="tip" part="tip"></div>
        </div>
      `;
    }
    filamentFill = filamentHost.shadowRoot.querySelector(".fill");
    const tip = filamentHost.shadowRoot.querySelector(".tip");
    if (reducedMotionQuery?.matches) {
      filamentFill.classList.add("reduced");
    }
    filamentHost.__polylensTip = tip;
  }

  function showFilamentProgress(done, total) {
    if (total <= 0) {
      hideFilament(0);
      return;
    }
    ensureFilament();
    clearTimeout(filamentHideTimer);
    filamentHost.hidden = false;
    const ratio = Math.max(0, Math.min(1, done / total));
    const percent = `${(ratio * 100).toFixed(2)}%`;
    filamentFill.style.width = percent;
    const tip = filamentHost.__polylensTip;
    if (tip) {
      tip.style.left = `calc(${percent} - 28px)`;
    }
    filamentHost.dataset.state = ratio >= 1 ? "done" : "active";
    if (ratio >= 1) {
      hideFilament(520);
    }
  }

  function hideFilament(delay = 0) {
    if (!filamentHost) {
      return;
    }
    clearTimeout(filamentHideTimer);
    filamentHideTimer = setTimeout(() => {
      if (filamentHost) {
        filamentHost.hidden = true;
        if (filamentFill) {
          filamentFill.style.width = "0%";
        }
        const tip = filamentHost.__polylensTip;
        if (tip) {
          tip.style.left = "-28px";
        }
        filamentHost.dataset.state = "";
      }
    }, delay);
  }

  function clearTranslationVisuals() {
    clearAllChunksInFlight();
    clearFlashHighlights();
    hideFilament(0);
    chunksTotal = 0;
    chunksDone = 0;
  }

  const INDICATOR_LOGO = `
    <svg class="logo" part="logo" viewBox="0 0 1024 1024" aria-hidden="true">
      <defs>
        <clipPath id="polylens-indicator-icon-shape">
          <rect width="1024" height="1024" rx="230"></rect>
        </clipPath>
      </defs>
      <g clip-path="url(#polylens-indicator-icon-shape)">
        <rect width="1024" height="1024" fill="white"></rect>
        <rect width="1024" height="297" fill="#1D4ED8"></rect>
        <rect y="292" width="1024" height="5" fill="black" opacity="0.06"></rect>
        <circle cx="133" cy="148" r="28" fill="white" opacity="0.95"></circle>
        <circle cx="215" cy="148" r="28" fill="white" opacity="0.65"></circle>
        <circle cx="297" cy="148" r="28" fill="white" opacity="0.4"></circle>
        <rect x="397" y="97" width="563" height="102" rx="51" fill="white"></rect>
        <circle cx="455" cy="148" r="13" fill="#9CA3AF"></circle>
        <rect x="494" y="140" width="410" height="15" rx="7.5" fill="#D1D5DB"></rect>
        <path d="M1094 272H492L397 0H10L563 1493H1022L1575 0H1188ZM588 549H997L793 1143Z" fill="#1F2937" transform="translate(98.52,685.78) scale(0.11719,-0.11719)"></path>
        <path d="M674 504Q562 504 505.5 466Q449 428 449 354Q449 286 494.5 247.5Q540 209 621 209Q722 209 791 281.5Q860 354 860 463V504ZM1221 639V0H860V166Q788 64 698 17.5Q608 -29 479 -29Q305 -29 196.5 72.5Q88 174 88 336Q88 533 223.5 625Q359 717 649 717H860V745Q860 830 793 869.5Q726 909 584 909Q469 909 370 886Q271 863 186 817V1090Q301 1118 417 1132.5Q533 1147 649 1147Q952 1147 1086.5 1027.5Q1221 908 1221 639Z" fill="#1F2937" transform="translate(284.26,685.78) scale(0.11719,-0.11719)"></path>
        <path d="M483.9 600L615.9 600M588.9 562L633.9 600L588.9 638" fill="none" stroke="#1D4ED8" stroke-width="26" stroke-linecap="round" stroke-linejoin="round"></path>
        <path d="M412 822C435 779 458 722 469 681H44V564H202C256 423 326 302 416 202C312 121 182 64 25 25C49 -3 85 -59 98 -88C259 -41 394 26 505 116C611 27 740 -39 898 -81C916 -48 952 4 979 31C828 65 702 125 598 204C687 301 755 420 806 564H960V681H524L609 708C597 749 567 813 540 860ZM507 286C430 365 370 459 326 564H672C631 454 577 362 507 286Z" fill="#1D4ED8" transform="translate(686.93,692.64) scale(0.24,-0.24)"></path>
        <rect x="272" y="838" width="480" height="22" rx="11" fill="#E5E7EB"></rect>
        <rect x="212" y="890" width="600" height="22" rx="11" fill="#E5E7EB"></rect>
        <rect x="312" y="942" width="400" height="22" rx="11" fill="#E5E7EB"></rect>
      </g>
    </svg>
  `;

  function ensureIndicator() {
    if (indicatorHost && indicatorText) {
      return;
    }

    indicatorHost = document.getElementById(INDICATOR_HOST_ID);
    if (!indicatorHost) {
      indicatorHost = document.createElement("div");
      indicatorHost.id = INDICATOR_HOST_ID;
      indicatorHost.style.all = "initial";
      indicatorHost.style.position = "fixed";
      indicatorHost.style.right = "max(14px, env(safe-area-inset-right))";
      indicatorHost.style.bottom = "max(14px, env(safe-area-inset-bottom))";
      indicatorHost.style.zIndex = "2147483647";
      // The host can be wider than what it shows; only its controls take taps.
      indicatorHost.style.pointerEvents = "none";
      (document.documentElement || document.body).appendChild(indicatorHost);
    }

    if (!indicatorHost.shadowRoot) {
      const root = indicatorHost.attachShadow({ mode: "open" });
      root.innerHTML = `
        <style>
          :host {
            all: initial;
            color-scheme: light dark;
            --ink: #1d1d1f;
            --secondary: rgba(60, 60, 67, 0.72);
            --hairline: rgba(255, 255, 255, 0.48);
            --fill: rgba(120, 120, 128, 0.14);
            --surface: rgba(255, 255, 255, 0.62);
            --shadow-glass: inset 0 1px 0 rgba(255, 255, 255, 0.72), inset 0 -1px 0 rgba(255, 255, 255, 0.18), 0 0 0 0.5px rgba(255, 255, 255, 0.44), 0 0 0 1px rgba(60, 60, 67, 0.08);
          }
          .indicator,
          .indicator *,
          .launcher {
            box-sizing: border-box;
          }
          [hidden] {
            display: none !important;
          }
          .launcher {
            align-items: center;
            display: flex;
            height: 44px;
            justify-content: center;
            margin-left: auto;
            min-width: 44px;
            padding: 0;
            pointer-events: auto;
            position: relative;
            width: 44px;
            background: var(--surface);
            -webkit-backdrop-filter: blur(24px) saturate(1.5);
            backdrop-filter: blur(24px) saturate(1.5);
            box-shadow: var(--shadow-glass), 0 10px 26px -18px rgba(0, 0, 0, 0.42);
          }
          .launcher.attention::after {
            background: #c92332;
            border: 2px solid white;
            border-radius: 999px;
            content: "";
            height: 10px;
            position: absolute;
            right: 0;
            top: 0;
            width: 10px;
          }
          .launcher.attention.paused::after {
            background: #ff9f0a;
          }
          .indicator {
            align-items: center;
            -webkit-backdrop-filter: blur(24px) saturate(1.5);
            backdrop-filter: blur(24px) saturate(1.5);
            background: var(--surface);
            border: 1px solid var(--hairline);
            border-radius: 999px;
            box-shadow: var(--shadow-glass), 0 10px 26px -18px rgba(0, 0, 0, 0.42);
            color: var(--ink);
            display: inline-flex;
            font: 12px -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", sans-serif;
            font-weight: 650;
            gap: 7px;
            letter-spacing: 0;
            line-height: 1.15;
            max-width: calc(100vw - 28px);
            min-height: 44px;
            padding: 6px;
            pointer-events: auto;
          }
          .status {
            align-items: center;
            background: transparent;
            border: 0;
            color: inherit;
            cursor: default;
            display: inline-flex;
            flex: 1 1 auto;
            font: inherit;
            gap: 8px;
            line-height: inherit;
            margin: 0;
            min-height: 32px;
            min-width: 0;
            padding: 0 4px 0 3px;
            text-align: left;
          }
          .logo {
            flex: 0 0 auto;
            width: 26px;
            height: 26px;
            border-radius: 8px;
            box-shadow: 0 1px 3px rgba(0, 0, 0, 0.14);
          }
          .status-copy {
            display: grid;
            gap: 0;
            min-width: 0;
          }
          .status-copy b,
          .status-copy span {
            overflow: hidden;
            text-overflow: ellipsis;
            white-space: nowrap;
          }
          .status-copy b {
            color: var(--ink);
            font-size: 12px;
            font-weight: 760;
          }
          .status-copy span {
            color: var(--secondary);
            font-size: 11px;
            font-weight: 650;
          }
          .indicator.error {
            align-items: start;
            border-color: color-mix(in srgb, #c92332 48%, var(--hairline));
            border-radius: 28px;
            color: color-mix(in srgb, #c92332 90%, var(--ink));
            display: grid;
            grid-template-columns: minmax(0, 1fr);
            gap: 12px;
            max-width: calc(100vw - 28px);
            overflow: hidden;
            padding: 14px;
            width: min(420px, calc(100vw - 28px));
          }
          .indicator.error .status {
            align-items: start;
            display: grid;
            grid-template-columns: 26px minmax(0, 1fr);
            gap: 9px;
            min-height: 32px;
            min-width: 0;
            padding: 0;
            width: 100%;
          }
          .indicator.paused {
            border-radius: 24px;
            max-width: min(480px, calc(100vw - 28px));
          }
          /* What to do next is in this text: never cut it off. */
          .indicator.paused .text {
            line-height: 1.25;
            overflow: visible;
            overflow-wrap: anywhere;
            text-overflow: clip;
            white-space: normal;
          }
          .indicator.untranslated .toggle-display {
            display: none;
          }
          .indicator.error .actions {
            align-self: start;
            display: flex;
            gap: 7px;
            justify-content: end;
            max-width: 100%;
            min-width: 0;
            padding-inline-end: 2px;
            justify-self: stretch;
          }
          .indicator.error .status-copy {
            gap: 2px;
            min-width: 0;
          }
          .indicator.error .text {
            display: block;
            line-height: 1.25;
            max-width: 100%;
            overflow: visible;
            text-overflow: clip;
            white-space: normal;
            overflow-wrap: anywhere;
          }
          .text {
            overflow: hidden;
            text-overflow: ellipsis;
            white-space: nowrap;
          }
          .actions {
            display: inline-flex;
            align-items: center;
            gap: 5px;
          }
          button {
            appearance: none;
            -webkit-backdrop-filter: blur(18px) saturate(1.4);
            backdrop-filter: blur(18px) saturate(1.4);
            background: var(--fill);
            border: 0;
            border-radius: 999px;
            color: var(--ink);
            cursor: pointer;
            font: 12px -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
            font-weight: 720;
            line-height: 1;
            margin: 0;
            min-height: 32px;
            min-width: 32px;
            padding: 0 12px;
            white-space: nowrap;
          }
          .toggle-display {
            min-width: 106px;
          }
          .icon-button {
            align-items: center;
            display: inline-flex;
            justify-content: center;
            min-width: 32px;
            padding: 0;
            width: 32px;
          }
          .icon {
            display: block;
            height: 18px;
            position: relative;
            width: 18px;
          }
          .icon svg {
            display: none;
            height: 18px;
            width: 18px;
          }
          .pause .icon::before,
          .pause .icon::after {
            background: currentColor;
            border-radius: 1px;
            content: "";
            height: 16px;
            position: absolute;
            top: 1px;
            width: 5px;
          }
          .pause .icon::before { left: 3px; }
          .pause .icon::after { right: 3px; }
          .pause.resume .icon::before {
            background: transparent;
            border-bottom: 9px solid transparent;
            border-left: 13px solid currentColor;
            border-radius: 0;
            border-top: 9px solid transparent;
            height: 0;
            left: 4px;
            top: 0;
            width: 0;
          }
          .pause.resume .icon::after {
            content: none;
          }
          .pause.retry .icon::before {
            content: none;
          }
          .pause.retry .icon::after {
            content: none;
          }
          .pause.retry .icon svg {
            display: block;
          }
          .cancel .icon svg,
          .hide .icon svg {
            display: block;
          }
          /* Touch screens keep :hover on after a tap. */
          @media (hover: hover) {
            button:hover {
              background: color-mix(in srgb, var(--ink) 14%, transparent);
            }
          }
          button:active {
            background: color-mix(in srgb, var(--ink) 20%, transparent);
          }
          @media (prefers-color-scheme: dark) {
            :host {
              --ink: #f5f5f7;
              --secondary: rgba(235, 235, 245, 0.68);
              --hairline: rgba(235, 235, 245, 0.12);
              --fill: rgba(120, 120, 128, 0.24);
              --surface: rgba(44, 44, 46, 0.62);
              --shadow-glass: inset 0 1px 0 rgba(255, 255, 255, 0.16), inset 0 -1px 0 rgba(255, 255, 255, 0.06), 0 0 0 0.5px rgba(255, 255, 255, 0.12), 0 0 0 1px rgba(0, 0, 0, 0.2);
            }
          }
          /* Phones: span the width. !important because the host's inline
             "all: initial" otherwise beats every :host rule. */
          @media (max-width: 480px) {
            :host {
              left: max(14px, env(safe-area-inset-left)) !important;
            }
          }
          @media (hover: none), (pointer: coarse), (max-width: 480px) {
            .indicator {
              border-radius: 20px;
              display: grid;
              font-size: 14px;
              gap: 7px;
              grid-template-columns: minmax(0, 1fr) 44px 44px 44px;
              grid-template-areas:
                "status pause cancel hide"
                "toggle toggle toggle toggle";
              line-height: 1.2;
              min-height: 56px;
              padding: 8px;
              width: 100%;
            }
            .indicator.paused {
              border-radius: 20px;
              grid-template-areas:
                "status status status status"
                "toggle pause cancel hide";
              max-width: calc(100vw - 28px);
            }
            .indicator.paused .status {
              padding: 6px 8px;
            }
            .indicator.error {
              grid-template-columns: minmax(0, 1fr);
              grid-template-areas:
                "status"
                "actions";
              max-width: calc(100vw - 28px);
              width: min(390px, calc(100vw - 28px));
            }
            .status {
              grid-area: status;
              min-height: 44px;
              padding: 0 8px;
              width: 100%;
            }
            .text {
              align-self: center;
              min-width: 0;
            }
            .actions {
              grid-area: actions;
              display: inline-flex;
              gap: 6px;
              margin-left: 0;
            }
            button {
              font-size: 14px;
              margin: 0;
              min-height: 44px;
              min-width: 0;
              padding: 0 14px;
            }
            .toggle-display {
              min-width: 124px;
            }
            .actions {
              display: contents;
            }
            .indicator.error .actions {
              display: grid;
              gap: 7px;
              grid-area: actions;
              grid-template-areas: "toggle pause cancel hide";
              grid-template-columns: minmax(0, 1fr) 44px 44px 44px;
              justify-self: stretch;
              width: 100%;
            }
            .toggle-display {
              grid-area: toggle;
              width: 100%;
            }
            .pause {
              grid-area: pause;
            }
            .cancel {
              grid-area: cancel;
            }
            .hide {
              grid-area: hide;
            }
            .icon-button {
              min-width: 44px;
              padding: 0;
              width: 44px;
            }
          }
        </style>
        <button type="button" class="launcher" part="launcher" aria-label="Show Polylens controls" title="Polylens" hidden>
          ${INDICATOR_LOGO}
        </button>
        <div class="indicator" part="indicator">
          <span class="status" part="status">
            ${INDICATOR_LOGO}
            <span class="status-copy">
              <b>Polylens</b>
              <span class="text" part="text" role="status" aria-live="polite">Translating</span>
            </span>
          </span>
          <span class="actions" part="actions">
            <button type="button" class="toggle-display" part="toggle-display-button">Show Original</button>
            <button type="button" class="pause icon-button" aria-label="Pause translation" part="pause-button">
              <span class="icon" aria-hidden="true">
                <svg viewBox="0 0 24 24">
                  <path fill="currentColor" d="M17.65 6.35A7.95 7.95 0 0 0 12 4a8 8 0 1 0 7.75 10h-2.1A6 6 0 1 1 16.2 7.78L13 11h7V4z"></path>
                </svg>
              </span>
            </button>
            <button type="button" class="cancel icon-button" aria-label="Stop and restore original" title="Stop and restore original" part="cancel-button">
              <span class="icon" aria-hidden="true">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"><path d="M9 14 4 9l5-5"></path><path d="M4 9h10a6 6 0 0 1 0 12h-2"></path></svg>
              </span>
            </button>
            <button type="button" class="hide icon-button" aria-label="Hide controls" title="Hide controls" part="hide-button">
              <span class="icon" aria-hidden="true">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"><path d="m6 9 6 6 6-6"></path></svg>
              </span>
            </button>
          </span>
        </div>
      `;
    }

    indicatorElement = indicatorHost.shadowRoot.querySelector(".indicator");
    indicatorText = indicatorHost.shadowRoot.querySelector(".text");
    indicatorPauseButton = indicatorHost.shadowRoot.querySelector(".pause");
    indicatorToggleButton = indicatorHost.shadowRoot.querySelector(".toggle-display");
    indicatorCancelButton = indicatorHost.shadowRoot.querySelector(".cancel");
    indicatorPauseButton.addEventListener("click", toggleOverlayPause);
    indicatorToggleButton.addEventListener("click", toggleTranslatedDisplay);
    indicatorCancelButton.addEventListener("click", cancelTranslation);
    indicatorLauncher = indicatorHost.shadowRoot.querySelector(".launcher");
    indicatorLauncher.addEventListener("click", () => {
      dismissedMessage = null;
      setIndicatorCollapsed(false);
      indicatorPauseButton.focus?.({ preventScroll: true });
      if (indicatorState === "done") {
        scheduleIndicatorCollapse(INDICATOR_REOPENED_COLLAPSE_MS);
      }
    });
    indicatorHost.shadowRoot.querySelector(".hide").addEventListener("click", () => {
      dismissedMessage = indicatorText.textContent;
      setIndicatorCollapsed(true);
      indicatorLauncher.focus?.({ preventScroll: true });
    });
  }

  function setIndicatorCollapsed(collapsed) {
    clearTimeout(indicatorCollapseTimer);
    indicatorCollapsed = collapsed;
    if (indicatorElement && indicatorLauncher) {
      indicatorElement.hidden = collapsed;
      indicatorLauncher.hidden = !collapsed;
    }
  }

  function scheduleIndicatorCollapse(delay = INDICATOR_COLLAPSE_MS) {
    clearTimeout(indicatorCollapseTimer);
    indicatorCollapseTimer = setTimeout(() => {
      // Don't pull the bar out from under a pointer or keyboard user. `:hover`
      // only counts where hovering exists — it sticks after a tap on touch.
      const hovering = typeof matchMedia === "function" &&
        matchMedia("(hover: hover)").matches &&
        indicatorElement?.matches?.(":hover");
      if (hovering || indicatorHost?.shadowRoot?.activeElement?.matches?.(":focus-visible")) {
        scheduleIndicatorCollapse(delay);
        return;
      }
      setIndicatorCollapsed(true);
    }, delay);
  }

  function updateIndicatorControls() {
    indicatorElement?.classList.toggle("untranslated", translatedNodeIds.size === 0);
    if (indicatorPauseButton) {
      const isRetry = indicatorState === "error";
      indicatorPauseButton.classList.toggle("retry", isRetry);
      indicatorPauseButton.classList.toggle("resume", !isRetry && paused);
      const label = isRetry
        ? "Retry translation"
        : (paused ? "Resume translation" : "Pause translation");
      indicatorPauseButton.setAttribute("aria-label", label);
      indicatorPauseButton.title = isRetry ? "Retry" : (paused ? "Resume" : "Pause");
    }
    if (indicatorToggleButton) {
      indicatorToggleButton.textContent = showingOriginals ? "Show Translated" : "Show Original";
    }
  }

  function showIndicator(text, state = "working", { title } = {}) {
    if (translationCancelled) {
      hideIndicator(0);
      return;
    }
    ensureIndicator();
    clearTimeout(indicatorHideTimer);
    indicatorText.textContent = text;
    indicatorText.title = title || "";
    indicatorState = state;
    const indicator = indicatorElement || indicatorHost.shadowRoot.querySelector(".indicator");
    indicator.classList.toggle("done", state !== "working");
    indicator.classList.toggle("paused", state === "paused");
    indicator.classList.toggle("error", state === "error");
    const needsAttention = state === "error" || state === "paused";
    indicatorLauncher?.classList.toggle("attention", needsAttention);
    indicatorLauncher?.classList.toggle("paused", state === "paused");
    clearTimeout(indicatorCollapseTimer);
    if (needsAttention) {
      setIndicatorCollapsed(text === dismissedMessage);
    } else if (state === "done" && !indicatorCollapsed) {
      scheduleIndicatorCollapse();
    }
    updateIndicatorControls();
    indicatorHost.style.display = "block";
    indicatorHost.hidden = false;
  }

  function hideIndicator(delay = 0) {
    if (!indicatorHost) {
      return;
    }
    clearTimeout(indicatorHideTimer);
    if (delay <= 0) {
      indicatorHost.hidden = true;
      indicatorHost.style.display = "none";
      return;
    }
    indicatorHideTimer = setTimeout(() => {
      if (indicatorHost) {
        indicatorHost.hidden = true;
        indicatorHost.style.display = "none";
      }
    }, delay);
  }

  function restoreTranslatedNodes() {
    for (const id of translatedNodeIds) {
      forgetTranslation(nodeById.get(id));
    }
    pendingNodeIds.clear();
  }

  function applyTranslatedDisplayMode() {
    releaseEditedNodes();
    for (const id of translatedNodeIds) {
      const node = nodeById.get(id);
      if (!node) {
        continue;
      }

      const text = showingOriginals ? originalTextByNode.get(node) : translatedTextByNode.get(node);
      if (text !== undefined) {
        setNodeText(node, text);
      }
    }
  }

  function toggleTranslatedDisplay() {
    showingOriginals = !showingOriginals;
    applyTranslatedDisplayMode();
    updateIndicatorControls();
    if (indicatorState === "done") {
      scheduleIndicatorCollapse();
    }
  }

  // Make the current pass obsolete and release everything it held, so the next
  // one can start without waiting for its requests. Those can't be aborted;
  // their results (and the usage they report) are dropped when they arrive.
  function abandonActiveRun() {
    activeRun = null;
    translating = false;
    rerunAfterTranslation = false;
    pendingNodeIds.clear();
    clearTranslationVisuals();
  }

  // Call before adopting a message's settings. A pass keeps the language and
  // scope it started with, so changing either abandons it. A start with the
  // same settings joins the running pass instead: restarting would pay again
  // for the requests in flight.
  function abandonRunIfSettingsChange(message) {
    const languageChanged = (message.targetLang || targetLang) !== targetLang;
    const scopeChanged = (message.articleDetectionEnabled ?? articleDetectionEnabled) !== articleDetectionEnabled;
    if (languageChanged || scopeChanged) {
      abandonActiveRun();
    }
    if (languageChanged) {
      // Text already in the old language must be collected again.
      restoreTranslatedNodes();
    }
  }

  function cancelTranslation() {
    translationCancelled = true;
    abandonActiveRun();
    enabled = false;
    paused = true;
    showingOriginals = false;
    rerunAfterTranslation = false;
    clearTimeout(scrollTimer);
    waitingStart = null;
    restoreTranslatedNodes();
    resetSession();
    clearTranslationVisuals();
    hideIndicator(0);
  }

  function pauseTranslation(message = "Translation paused") {
    paused = true;
    pausedByDismissal = false;
    rerunAfterTranslation = false;
    clearTimeout(scrollTimer);
    clearTimeout(settleTimer);
    pendingNodeIds.clear();
    showIndicator(message, "paused");
  }

  function pageIsHidden() {
    return document.hidden || document.visibilityState === "hidden";
  }

  // Primary-subtag comparison: doc lang "en-GB" matches target "EN-US" ("en"
  // === "en"). Conservative on missing data — no doc lang means no match, so
  // pages without the attribute always translate normally.
  function languagesMatch(docLang, target) {
    const docPrimary = (docLang || "").trim().split("-")[0].toLowerCase();
    const targetPrimary = (target || "").trim().split("-")[0].toLowerCase();
    return Boolean(docPrimary) && docPrimary === targetPrimary;
  }

  function pageLanguageMatchesTarget() {
    return languagesMatch(document.documentElement?.lang, targetLang);
  }

  function languageDisplayName(code) {
    const primary = (code || "").split("-")[0].toLowerCase();
    try {
      const name = new Intl.DisplayNames(["en"], { type: "language" }).of(primary);
      if (name && name.toLowerCase() !== primary) {
        return name;
      }
    } catch {
      // Fall through to the raw code.
    }
    return code;
  }

  function pauseForPageDismissal() {
    // After a failed pass there is nothing running to pause, and replacing the
    // error here would hide it from the popup, whose opening is itself a
    // "dismissal" on iOS.
    if (!enabled || paused || translationCancelled || (lastPassFailed && !translating)) {
      return;
    }
    pauseTranslation("Translation paused");
    pausedByDismissal = true;
  }

  function resumeTranslation() {
    if (translationCancelled) {
      return;
    }
    enabled = true;
    paused = false;
    pausedByDismissal = false;
    // An explicit resume overrides the same-language skip for this page
    // session — it's the "translate anyway" gesture the skip message asks for.
    languageSkipOverridden = true;
    // Likewise, resuming at the token limit grants one more allowance. Without
    // this the very next request hits the same limit and pauses again.
    if (limitReached) {
      limitReached = false;
      sessionUsage = emptyUsage();
      userInputSinceAllowance = false;
    }
    allowAutoPasses();
    showIndicator("Translation active", "done");
    translateVisible();
  }

  function retryTranslation() {
    if (translationCancelled) {
      return;
    }
    enabled = true;
    paused = false;
    rerunAfterTranslation = false;
    allowAutoPasses();
    showIndicator("Retrying translation");
    translateVisible().catch((error) => {
      console.warn(error?.message || "Translation failed");
    });
  }

  function toggleOverlayPause(event) {
    // The bar is in an open shadow root, so page scripts can click it too. Only
    // the user may resume or retry; pressing the button by keyboard is trusted.
    if (!event.isTrusted) {
      return;
    }
    if (indicatorState === "error") {
      retryTranslation();
      return;
    }
    if (paused) {
      resumeTranslation();
    } else {
      pauseTranslation();
    }
  }

  function isEditable(element) {
    return Boolean(element.closest("[contenteditable=''], [contenteditable='true'], [contenteditable='plaintext-only']"));
  }

  function shouldSkipElement(element) {
    if (!element) {
      return true;
    }
    if (SKIPPED_TAGS.has(element.tagName)) {
      return true;
    }
    if (element.closest("script, style, noscript, textarea, input, select, option, code, pre, kbd, samp, svg, canvas")) {
      return true;
    }
    if (element.closest("[aria-hidden='true'], [hidden]")) {
      return true;
    }
    if (isEditable(element)) {
      return true;
    }

    const style = getComputedStyle(element);
    return style.display === "none" || style.visibility === "hidden" || Number(style.opacity) === 0;
  }

  function isVisibleTextNode(node) {
    const text = node.nodeValue || "";
    if (!text.trim()) {
      return false;
    }

    const parent = node.parentElement;
    if (shouldSkipElement(parent)) {
      return false;
    }

    const range = document.createRange();
    range.selectNodeContents(node);
    const rects = Array.from(range.getClientRects());
    range.detach();

    // With scroll translation on, accept text up to half a viewport above and
    // below the visible area so it's already translated (or in flight) when
    // the user scrolls to it — otherwise every scroll pays the debounce plus a
    // provider round-trip on screen. A one-shot translate stays viewport-only.
    const lookahead = scrollTranslationEnabled ? window.innerHeight * VIEWPORT_LOOKAHEAD_FACTOR : 0;

    return rects.some((rect) => {
      if (rect.width <= 0 || rect.height <= 0) {
        return false;
      }
      return rect.bottom >= -lookahead &&
        rect.right >= 0 &&
        rect.top <= window.innerHeight + lookahead &&
        rect.left <= window.innerWidth;
    });
  }

  function collectRoots(root) {
    const roots = [root];
    const elements = root.querySelectorAll ? root.querySelectorAll("*") : [];

    for (const element of elements) {
      if (element.id === INDICATOR_HOST_ID || element.id === FILAMENT_HOST_ID) {
        continue;
      }
      if (element.shadowRoot) {
        roots.push(...collectRoots(element.shadowRoot));
      }
      // Closed shadow roots are unreachable on Safari/Chrome — skipped intentionally.
    }

    return roots;
  }

  function readableText(element) {
    return (element?.textContent || "").trim().replace(/\s+/g, " ");
  }

  function articleCandidates() {
    const selectors = [
      "article",
      "main",
      "[role='main']",
      "[itemtype*='Article']",
      "[itemtype*='article']",
      "[class]",
      "[id]"
    ];
    return Array.from(new Set(selectors.flatMap((selector) => {
      const elements = Array.from(document.querySelectorAll(selector));
      if (selector === "[class]" || selector === "[id]") {
        return elements.filter((element) => {
          const value = `${element.id || ""} ${element.className || ""}`.toLowerCase();
          return value.includes("article") || value.includes("content") || value.includes("story");
        });
      }
      return elements;
    })));
  }

  function detectArticleScope() {
    if (!articleDetectionEnabled || typeof Readability !== "function") {
      return null;
    }

    let article;
    try {
      article = new Readability(document.cloneNode(true), {
        charThreshold: ARTICLE_TEXT_THRESHOLD
      }).parse();
    } catch {
      return null;
    }

    const articleText = readableText({ textContent: article?.textContent || "" });
    if (!article || articleText.length < ARTICLE_TEXT_THRESHOLD) {
      return null;
    }

    const title = normalizeCacheText(article.title || document.title || "").toLowerCase();
    let best = null;
    let bestScore = 0;

    for (const candidate of articleCandidates()) {
      if (shouldSkipElement(candidate)) {
        continue;
      }

      const text = readableText(candidate);
      if (text.length < ARTICLE_TEXT_THRESHOLD) {
        continue;
      }

      const heading = normalizeCacheText(candidate.querySelector("h1, h2")?.textContent || "").toLowerCase();
      const titleScore = title && (heading.includes(title) || title.includes(heading)) ? 2000 : 0;
      const lengthScore = Math.min(text.length, articleText.length);
      const linkCount = candidate.querySelectorAll("a").length;
      const linkPenalty = Math.min(linkCount * 40, 2000);
      const score = lengthScore + titleScore - linkPenalty;

      if (score > bestScore) {
        best = candidate;
        bestScore = score;
      }
    }

    return best;
  }

  function translationRoot() {
    if (!articleDetectionEnabled) {
      return document;
    }
    // A site can replace its article container without changing the URL; the
    // detached one would never yield text again.
    if (!articleScopeResolved || (articleScopeRoot && !articleScopeRoot.isConnected)) {
      articleScopeRoot = detectArticleScope();
      articleScopeResolved = true;
    }
    if (articleScopeRoot) {
      showIndicator("Translating article");
    }
    return articleScopeRoot || document;
  }

  const INLINE_TAGS = new Set([
    "A", "ABBR", "B", "BDI", "BDO", "BIG", "CITE", "CODE", "DATA", "DEL",
    "DFN", "EM", "FONT", "I", "INS", "KBD", "MARK", "NOBR", "Q", "RUBY", "S",
    "SAMP", "SMALL", "SPAN", "STRIKE", "STRONG", "SUB", "SUP", "TIME", "TT",
    "U", "VAR", "WBR"
  ]);
  // Inline wrappers a publisher uses to style the first word / drop-cap letter
  // of a paragraph. Deliberately excludes <a> so a link is never folded away.
  const LEAD_IN_WRAPPER_TAGS = new Set([
    "SPAN", "STRONG", "B", "EM", "I", "MARK", "U", "SMALL", "FONT",
    "ABBR", "CITE", "Q", "SUP", "SUB", "BIG", "TT"
  ]);
  const LEAD_IN_MAX_LENGTH = 32;
  // A block whose subtree contains any of these is translated per text node
  // instead of being merged, so the element's own text node is never blanked.
  const NON_MERGEABLE_SELECTOR = "a, button, summary, [role='link'], [role='button'], [contenteditable]";
  // Guard against a mis-detected "block" (e.g. a giant container) becoming one
  // oversized segment the batcher can't split. Real paragraphs are far smaller.
  const BLOCK_MERGE_MAX_CHARS = 6000;
  // Cap on inline atoms (links) per templated paragraph; beyond this the block
  // falls back to per-node rather than producing an unwieldy anchored split.
  const TEMPLATE_MAX_ATOMS = 64;

  function isInlineTag(element) {
    return Boolean(element) && INLINE_TAGS.has(element.tagName);
  }

  function nearestBlockAncestor(node) {
    let element = node.parentElement;
    while (element && isInlineTag(element)) {
      element = element.parentElement;
    }
    return element;
  }

  // True when nothing but whitespace precedes `node` up to its block ancestor —
  // i.e. it really is the first text in the paragraph, not mid-sentence emphasis.
  function startsBlock(node) {
    let current = node;
    while (current) {
      let sibling = current.previousSibling;
      while (sibling) {
        if (sibling.nodeType === Node.TEXT_NODE) {
          if ((sibling.nodeValue || "").trim()) {
            return false;
          }
        } else if (sibling.nodeType === Node.ELEMENT_NODE && (sibling.textContent || "").trim()) {
          return false;
        }
        sibling = sibling.previousSibling;
      }
      const parent = current.parentElement;
      if (!parent || !isInlineTag(parent)) {
        return true;
      }
      current = parent;
    }
    return true;
  }

  // A short, styled first fragment ("MAKSUTTOMALLA" in <strong>, or a drop-cap
  // "M" in a <span>) that must be translated together with the rest of its
  // paragraph instead of in isolation — translating it alone drops the sentence
  // context and yields disconnected, often wrong output ("FREE" + "The education
  // has aimed…" for "Maksuttomalla opetuksella on pyritty…").
  function isLeadInFragment(node) {
    const parent = node.parentElement;
    if (!parent || !LEAD_IN_WRAPPER_TAGS.has(parent.tagName)) {
      return false;
    }
    const text = (node.nodeValue || "").trim();
    if (!text || text.length > LEAD_IN_MAX_LENGTH || /\s/.test(text)) {
      return false;
    }
    return startsBlock(node);
  }

  // Choose which body text node receives the bulk of a merged translation.
  // Prefer a node that is a direct child of the block (not wrapped in inline
  // styling) so the receiver doesn't inherit a stray <b>/<i>; among those, the
  // longest run — usually the main prose. `start` skips a preserved lead-in node.
  function pickReceiverIndex(nodes, start) {
    const block = nearestBlockAncestor(nodes[start]);
    let best = start;
    let bestScore = -Infinity;
    for (let i = start; i < nodes.length; i += 1) {
      const length = (nodes[i].nodeValue || "").trim().length;
      const direct = nodes[i].parentElement === block ? 1 : 0;
      const score = direct * 1e7 + length;
      if (score > bestScore) {
        bestScore = score;
        best = i;
      }
    }
    return best;
  }

  // Build one segment from all visible text nodes of a block. The nodes are
  // translated together for context; applyBlockSegment redistributes the result
  // (see there). `leadMode` is set only when the first node is a styled lead-in
  // worth preserving — "letter" for a drop cap, "word" for a styled first word.
  function buildBlockSegment(nodes) {
    const ids = new Array(nodes.length);
    let raw = "";
    for (let i = 0; i < nodes.length; i += 1) {
      ids[i] = nodeId(nodes[i]);
      raw += nodes[i].nodeValue || "";
    }

    const text = raw.trim();
    if (text.length < 2) {
      return null;
    }

    const leadMode = nodes.length > 1 && isLeadInFragment(nodes[0])
      ? ((nodes[0].nodeValue || "").trim().length === 1 ? "letter" : "word")
      : null;

    return {
      id: ids[0],
      text,
      leading: raw.match(/^\s*/)?.[0] || "",
      trailing: raw.match(/\s*$/)?.[0] || "",
      cacheKey: cacheKey(text),
      originals: nodes.map((node) => node.nodeValue),
      members: {
        nodes,
        ids,
        leadMode,
        receiverIndex: pickReceiverIndex(nodes, leadMode ? 1 : 0)
      }
    };
  }

  // A block holds an atom whose own text node must survive (a link, button,
  // editable …). Such blocks are translated as a template (links preserved) or,
  // if there is no surrounding text, per node — never blanked-merged.
  function blockHasAtoms(block) {
    return Boolean(block && block.querySelector && block.querySelector(NON_MERGEABLE_SELECTOR));
  }

  // The nearest ancestor of `node` (below `block`) that is an atom, or null when
  // `node` is free-flowing block text. Determines link vs. surrounding text.
  function atomAncestor(node, block) {
    let element = node.parentElement;
    while (element && element !== block) {
      if (element.matches && element.matches(NON_MERGEABLE_SELECTOR)) {
        return element;
      }
      element = element.parentElement;
    }
    return null;
  }

  function withinMergeSize(nodes) {
    let chars = 0;
    for (const node of nodes) {
      chars += (node.nodeValue || "").length;
      if (chars > BLOCK_MERGE_MAX_CHARS) {
        return false;
      }
    }
    return true;
  }

  // Build a template segment for a block that mixes free text with inline atoms
  // (typically linked names). The whole, natural paragraph — atom text and all —
  // is sent as one translation unit so the model produces coherent output (no
  // fragmentation artifacts like a stray period before a name, no per-clause
  // mistranslation). Each atom records its `atomText` so applyTemplateSegment can
  // locate it (echoed verbatim, being a proper noun) in the result and write the
  // surrounding text back around the untouched link. Returns null when the block
  // isn't a good template fit (no atoms, no surrounding text, too many atoms, or
  // too short) so the caller can fall back to per-node.
  function buildTemplateSegment(group) {
    const block = group.block;
    const parts = [];
    let current = null;
    for (const node of group.nodes) {
      const atom = atomAncestor(node, block);
      if (atom) {
        if (current && current.type === "atom" && current.atom === atom) {
          current.nodes.push(node);
        } else {
          current = { type: "atom", atom, nodes: [node] };
          parts.push(current);
        }
      } else if (current && current.type === "text") {
        current.nodes.push(node);
      } else {
        current = { type: "text", nodes: [node] };
        parts.push(current);
      }
    }

    const atomCount = parts.filter((part) => part.type === "atom").length;
    const hasText = parts.some(
      (part) => part.type === "text" && part.nodes.some((node) => (node.nodeValue || "").trim())
    );
    if (atomCount === 0 || atomCount > TEMPLATE_MAX_ATOMS || !hasText) {
      return null;
    }

    let raw = "";
    const freeIds = [];
    for (const part of parts) {
      for (const node of part.nodes) {
        raw += node.nodeValue || "";
      }
      if (part.type === "text") {
        for (const node of part.nodes) {
          freeIds.push(nodeId(node));
        }
      } else {
        // The anchor: the link's text as it should appear, verbatim, in the
        // translation. Leave its nodes in place; marking them as "translated"
        // is deferred to applyTemplateSegment's success path so that a failed
        // chunk (e.g. provider 429) does NOT leak atom ids into
        // translatedNodeIds — that leak previously stuck linked paragraphs in
        // a half-translated state until the user did a full
        // cancelTranslation / extension reopen, because collectVisibleSegments
        // would skip those nodes on every subsequent retry.
        part.atomText = (part.atom.textContent || "").trim().replace(/\s+/g, " ");
      }
    }

    const text = raw.trim();
    if (text.length < 2) {
      return null;
    }

    return {
      id: freeIds[0],
      text,
      leading: "",
      trailing: "",
      cacheKey: cacheKey(text),
      originals: parts.flatMap((part) => part.nodes.map((node) => node.nodeValue)),
      members: { kind: "template", parts, freeIds }
    };
  }

  // Per-node sources for a block we won't merge (it holds links etc.), still
  // applying the safe two-node lead-in merge — which only rewrites the two nodes
  // in place and never blanks anything, so it can't break a link.
  function collectUnmergedSources(nodes) {
    const sources = [];
    for (let i = 0; i < nodes.length; i += 1) {
      const next = nodes[i + 1];
      let source = null;
      if (next && isLeadInFragment(nodes[i]) && nearestBlockAncestor(nodes[i]) === nearestBlockAncestor(next)) {
        source = buildBlockSegment([nodes[i], next]);
        if (source) {
          i += 1;
        }
      }
      if (!source) {
        source = buildBlockSegment([nodes[i]]);
      }
      if (source) {
        sources.push(source);
      }
    }
    return sources;
  }

  function collectVisibleSegments() {
    const segments = [];
    let cachedCount = 0;
    let nextReadyAt = Infinity;
    const lostByBlock = new Map();
    releaseEditedNodes();
    const roots = collectRoots(translationRoot());

    for (const root of roots) {
      const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
        acceptNode(node) {
          if (!isVisibleTextNode(node)) {
            return NodeFilter.FILTER_REJECT;
          }
          const id = nodeId(node);
          if (translatedNodeIds.has(id) || pendingNodeIds.has(id)) {
            return NodeFilter.FILTER_REJECT;
          }
          return NodeFilter.FILTER_ACCEPT;
        }
      });

      // Group consecutive text nodes by their block ancestor. Nodes of one block
      // are contiguous in document order, so a single pass clusters each block.
      const groups = [];
      let node;
      while ((node = walker.nextNode())) {
        const block = nearestBlockAncestor(node);
        const last = groups[groups.length - 1];
        if (last && block && last.block === block) {
          last.nodes.push(node);
        } else {
          groups.push({ block, nodes: [node] });
        }
      }

      for (const group of groups) {
        let groupSources;
        if (!group.block || group.nodes.length < 2) {
          groupSources = collectUnmergedSources(group.nodes);
        } else if (blockHasAtoms(group.block)) {
          // Links/buttons inside the block: translate as a template so the whole
          // sentence keeps context and the atoms survive; fall back per-node when
          // it isn't a clean template fit (e.g. a block that is only a link).
          const template = buildTemplateSegment(group);
          groupSources = template ? [template] : collectUnmergedSources(group.nodes);
        } else if (withinMergeSize(group.nodes)) {
          groupSources = [buildBlockSegment(group.nodes)].filter(Boolean);
        } else {
          groupSources = collectUnmergedSources(group.nodes);
        }

        for (const source of groupSources) {
          // Blank ones are left out, unless Polylens blanked them: once they get
          // text, that text is new.
          source.nearbyNodes = new Set(textNodesAcross(segmentHighlightNodes(source))
            .filter((node) => node.nodeValue.trim() || unitByNode.has(node)));
          const cached = translationCache.get(source.cacheKey);
          const readyAt = segmentReadyAt(trackSiteEdits(source, lostByBlock), Boolean(cached));
          if (readyAt > Date.now()) {
            nextReadyAt = Math.min(nextReadyAt, readyAt);
            continue;
          }
          if (cached) {
            cachedCount += applySource(source, cached);
            continue;
          }
          if (unansweredRequests.get(source.cacheKey) >= MAX_UNANSWERED_REQUESTS) {
            continue;
          }
          segments.push(source);
        }
      }
    }

    clearTimeout(settleTimer);
    if (nextReadyAt < Infinity) {
      settleTimer = setTimeout(scheduleScrollTranslation, nextReadyAt - Date.now());
    }
    return { segments, cachedCount };
  }

  function requestByteLength(segments) {
    return encoder.encode(JSON.stringify({ text: segments.map((segment) => segment.text) })).length;
  }

  function chunkSegments(segments) {
    const chunks = [];
    let current = [];

    for (const segment of segments) {
      // The first chunk uses a smaller count cap so the pass paints its first
      // translations quickly; the byte cap stays the same for every chunk.
      const maxTexts = chunks.length === 0 ? FIRST_CHUNK_MAX_TEXTS : MAX_TEXTS_PER_REQUEST;
      const candidate = [...current, segment];
      if (candidate.length > maxTexts || requestByteLength(candidate) > MAX_REQUEST_BYTES) {
        if (current.length > 0) {
          chunks.push(current);
        }
        current = [segment];
      } else {
        current = candidate;
      }
    }

    if (current.length > 0) {
      chunks.push(current);
    }

    return chunks;
  }

  // Run `run(item)` over `items` with up to `limit` workers. `shouldContinue`
  // is consulted before each new claim (pause/cancel/limit checks live there).
  // After the first rejection no new items are claimed; the most severe error is
  // rethrown once the in-flight work has settled.
  async function runWithConcurrency(items, limit, shouldContinue, run) {
    let nextIndex = 0;
    let worstError = null;

    const worker = async () => {
      while (!worstError && shouldContinue()) {
        const index = nextIndex;
        nextIndex += 1;
        if (index >= items.length) {
          return;
        }
        try {
          await run(items[index]);
        } catch (error) {
          if (!worstError || errorSeverity(error) > errorSeverity(worstError)) {
            worstError = error;
          }
          return;
        }
      }
    };

    await Promise.all(Array.from({ length: Math.min(limit, items.length) }, worker));
    if (worstError) {
      throw worstError;
    }
  }

  // Which error decides for a pass whose requests failed in different ways. One
  // that needs the user must not pass for a temporary one. An unreachable worker
  // ranks between them: it pauses, but a provider's rejection says more.
  function errorSeverity(error) {
    if (TRANSIENT_ERROR_CODES.has(error?.code)) {
      return 0;
    }
    return error?.code === "workerUnreachable" ? 1 : 2;
  }

  async function translateVisible() {
    if (!enabled || paused || translationCancelled || waitingStart) {
      return { translatedCount: 0 };
    }
    if (pageIsHidden()) {
      pauseForPageDismissal();
      return { translatedCount: 0, paused: true };
    }
    if (translating) {
      rerunAfterTranslation = true;
      return { translatedCount: 0, queued: true };
    }
    if (Date.now() < nextAutoPassAt) {
      // Queued before the last pass failed. The error stays on screen; this runs
      // after the backoff, or not at all if the user has to retry.
      scheduleScrollTranslation();
      return { translatedCount: 0 };
    }

    resetSessionIfPageChanged();

    // Don't burn tokens translating a page that already declares the target
    // language (the model would mostly paraphrase). The declared lang can be
    // wrong, so this is a soft stop: the paused indicator's resume button
    // overrides it for this page session.
    if (!languageSkipOverridden && pageLanguageMatchesTarget()) {
      pauseTranslation(`Page already appears to be in ${languageDisplayName(targetLang)} — resume to translate anyway`);
      return { translatedCount: 0, paused: true, skippedSameLanguage: true };
    }

    // Claim the run before the first await, or a second pass (or Restore) could
    // slip in while the cache loads.
    const run = { targetLang, limitReached: false };
    activeRun = run;
    translating = true;
    try {
      return await runTranslationPass(run);
    } finally {
      // An abandoned run no longer owns any of this state.
      if (activeRun === run) {
        activeRun = null;
        translating = false;
        pendingNodeIds.clear();
        if (rerunAfterTranslation && enabled && !paused && !translationCancelled && scrollTranslationEnabled) {
          rerunAfterTranslation = false;
          scheduleScrollTranslation();
        }
      }
    }
  }

  // The body of one pass. Only translateVisible calls it, after claiming `run`.
  async function runTranslationPass(run) {
    lastPassFailed = false;
    showIndicator("Finding text to translate");
    await ensurePersistedCacheLoaded();
    if (activeRun !== run) {
      return { translatedCount: 0, cancelled: true };
    }
    if (paused) {
      return { translatedCount: 0, paused: true };
    }
    const { segments, cachedCount } = collectVisibleSegments();
    if (!articleScopeRoot) {
      showIndicator("Translating visible text");
    }
    if (segments.length === 0) {
      showIndicator(scrollTranslationEnabled ? "Translation active" : "No visible text found", "done");
      return { translatedCount: cachedCount, usage: emptyUsage() };
    }

    const groupedSegments = new Map();
    const requestSegments = [];
    for (const segment of segments) {
      const group = groupedSegments.get(segment.cacheKey);
      if (group) {
        group.push(segment);
      } else {
        groupedSegments.set(segment.cacheKey, [segment]);
        requestSegments.push(segment);
      }
    }

    for (const segment of segments) {
      for (const id of segmentNodeIds(segment)) {
        pendingNodeIds.add(id);
      }
    }

    let translatedCount = 0;
    // Distinct requested segments that came back with usable text — compared
    // against requestSegments.length to detect a model dropping segments.
    let appliedRequestSegments = 0;
    const pageContext = {
      title: document.title || "",
      host: location.hostname || ""
    };

    const chunkBatches = chunkSegments(requestSegments);
    chunksTotal = chunkBatches.length;
    chunksDone = 0;
    if (chunksTotal > 0) {
      showFilamentProgress(0, chunksTotal);
    }

    // Chunks are dispatched up to TRANSLATE_CONCURRENCY at a time — each is
    // still one native message = one provider HTTP request, so the timeout
    // coordination is untouched; only more of them overlap. Known trade-off:
    // cumulativeUsage sent with a chunk can't include a sibling still in
    // flight, so the native session-limit check can overshoot by at most one
    // chunk's usage.
    let stopReason = null;
    let limitMessage = null;
    const defaultLimitMessage = "Paused: this page used its token limit. Resume to continue.";

    const runChunk = async (chunk) => {
      const inFlight = markChunkInFlight(chunk);

      let response;
      try {
        response = await sendMessageWithDeadline({
          type: "translateBatch",
          segments: chunk.map(({ id, text }) => ({ id, text })),
          targetLang: run.targetLang,
          sessionId,
          cumulativeUsage: sessionUsage,
          pageContext
        }, CHUNK_DEADLINE_MS);
      } finally {
        clearChunkInFlight(inFlight);
      }

      if (activeRun !== run) {
        return;
      }

      if (!response?.ok) {
        // The model already left out all of these texts beside others, so asking
        // for them alone fails like this. That is no reason to stop the page.
        if (NOTHING_USABLE_CODES.has(response?.error?.code) &&
            chunk.every((segment) => unansweredRequests.has(segment.cacheKey))) {
          countUnanswered(chunk);
          chunksDone += 1;
          showFilamentProgress(chunksDone, chunksTotal);
          return;
        }
        const error = new Error(response?.error?.message || "Translation failed.");
        error.code = response?.error?.code;
        throw error;
      }

      if (response.sessionLimitReached) {
        run.limitReached = true;
      }

      if (response.sessionLimitReached && (!response.translations || response.translations.length === 0)) {
        stopReason = "limit";
        limitMessage = limitMessage || response.message || defaultLimitMessage;
        return;
      }

      if (response.usage) {
        sessionUsage.inputTokens += response.usage.inputTokens || 0;
        sessionUsage.outputTokens += response.usage.outputTokens || 0;
        sessionUsage.totalTokens += response.usage.totalTokens || 0;
      }

      // Go by what the provider returned, not by what can still be applied.
      const answeredIds = new Set((response.translations || []).filter(({ text }) => text).map(({ id }) => id));
      countUnanswered(chunk.filter(({ id }) => !answeredIds.has(id)));

      const persistEntries = {};
      for (const translation of response.translations || []) {
        const source = chunk.find((segment) => segment.id === translation.id);
        if (!source || !translation.text) {
          continue;
        }

        appliedRequestSegments += 1;
        cacheTranslation(source.cacheKey, translation.text);
        persistEntries[source.cacheKey] = translation.text;
        for (const groupedSource of groupedSegments.get(source.cacheKey) || [source]) {
          translatedCount += applySource(groupedSource, translation.text);
        }
      }
      if (Object.keys(persistEntries).length > 0) {
        browser.runtime.sendMessage({ type: "storeTranslationCache", entries: persistEntries }).catch(() => {});
      }

      chunksDone += 1;
      showFilamentProgress(chunksDone, chunksTotal);

      if (response.sessionLimitReached) {
        stopReason = stopReason || "limit";
        limitMessage = limitMessage || response.message || defaultLimitMessage;
      }
    };

    try {
      await runWithConcurrency(chunkBatches, translateConcurrency, () => {
        if (activeRun !== run) {
          return false;
        }
        if (pageIsHidden()) {
          pauseForPageDismissal();
        }
        if (paused) {
          stopReason = stopReason || "paused";
          return false;
        }
        return !stopReason;
      }, runChunk);

      if (activeRun !== run) {
        return { translatedCount: translatedCount + cachedCount, cancelled: true };
      }

      if (stopReason === "limit") {
        limitReached = true;
        pauseTranslation(limitMessage || defaultLimitMessage);
        return {
          translatedCount: translatedCount + cachedCount,
          usage: sessionUsage,
          sessionLimitReached: true,
          message: limitMessage || defaultLimitMessage
        };
      }

      if (stopReason === "paused" || paused) {
        return { translatedCount: translatedCount + cachedCount, paused: true, usage: sessionUsage };
      }

      // A model that returned fewer items than asked leaves segments
      // untranslated with nothing to retrigger them on a static page (no
      // scroll, no mutation). Schedule one follow-up pass — only when this
      // pass made progress, so a model that keeps dropping the same segment
      // can't loop forever.
      if (appliedRequestSegments > 0 && appliedRequestSegments < requestSegments.length) {
        rerunAfterTranslation = true;
      }
      if (appliedRequestSegments > 0) {
        failedPasses = 0;
      }

      showIndicator(scrollTranslationEnabled ? "Translation active" : "Translation complete", "done");
      return { translatedCount: translatedCount + cachedCount, usage: sessionUsage };
    } catch (error) {
      if (activeRun !== run) {
        return { translatedCount: translatedCount + cachedCount, cancelled: true };
      }
      rerunAfterTranslation = false;
      hideFilament(0);
      if (error?.code === "workerUnreachable") {
        // Pause rather than just erroring: the paused indicator keeps the
        // instruction visible and its resume button doubles as a manual retry
        // once Safari is restarted.
        pauseTranslation(error.message);
        return { translatedCount: translatedCount + cachedCount, paused: true, usage: sessionUsage };
      }
      const detail = (error?.message || "").trim();
      lastPassFailed = true;
      limitAutoPasses(error);
      const indicatorLabel = detail
        ? `Translation failed — ${detail}`
        : "Translation failed";
      showIndicator(indicatorLabel, "error", { title: detail || "Translation failed" });
      throw error;
    }
  }

  function countUnanswered(segments) {
    for (const segment of segments) {
      unansweredRequests.set(segment.cacheKey, (unansweredRequests.get(segment.cacheKey) || 0) + 1);
    }
  }

  function limitAutoPasses(error) {
    clearTimeout(scrollTimer);
    failedPassesLeft -= 1;
    const mayRetry = TRANSIENT_ERROR_CODES.has(error?.code) && failedPassesLeft > 0;
    const backoff = mayRetry ? AUTO_RETRY_BACKOFF_MS[failedPasses] : undefined;
    failedPasses += 1;
    nextAutoPassAt = backoff === undefined ? Infinity : Date.now() + backoff;
  }

  // For the user's own actions only: start, resume and retry. The pass they run
  // right after replaces a start that is still waiting.
  function allowAutoPasses() {
    waitingStart = null;
    failedPasses = 0;
    failedPassesLeft = FAILED_PASS_BUDGET;
    unansweredRequests.clear();
    nextAutoPassAt = 0;
  }

  function scheduleScrollTranslation() {
    if (!enabled || paused || !scrollTranslationEnabled || nextAutoPassAt === Infinity) {
      return;
    }
    clearTimeout(scrollTimer);
    scrollTimer = setTimeout(() => {
      translateVisible().catch((error) => {
        console.warn(error?.message || "Translation failed");
      });
    }, Math.max(SCROLL_DEBOUNCE_MS, nextAutoPassAt - Date.now()));
  }

  // iOS Safari keeps the page hidden (and pauses requestAnimationFrame) while the
  // popup is open, and the visual viewport stays unsettled for a frame or two
  // after the popup closes. Running translateVisible() synchronously on the
  // popup's trigger then finds zero on-screen segments — getClientRects() is
  // empty and window.innerHeight is stale — so nothing translates until a scroll
  // forces a relayout. Deferring through two animation frames waits for the page
  // to become visible and lay out first (rAF callbacks don't fire while hidden).
  // The user's own starts lift the retry stop here and not earlier: a request
  // still in flight could fail while the frames are pending and set it again.
  function translateWhenVisible({ byUser = false } = {}) {
    const start = byUser ? {} : null;
    if (byUser) {
      waitingStart = start;
    }
    return new Promise((resolve) => {
      requestAnimationFrame(() => {
        requestAnimationFrame(() => {
          if (byUser) {
            if (waitingStart !== start) {
              // Restored, stopped, or replaced by a later action.
              resolve({ translatedCount: 0 });
              return;
            }
            allowAutoPasses();
          }
          resolve(translateVisible());
        });
      });
    });
  }

  function restoreOriginals() {
    translationCancelled = true;
    abandonActiveRun();
    showingOriginals = false;
    rerunAfterTranslation = false;
    restoreTranslatedNodes();
    enabled = false;
    paused = false;
    clearTimeout(scrollTimer);
    waitingStart = null;
    resetSession();
    clearTranslationVisuals();
    hideIndicator();
    return { restored: true };
  }

  function translationState() {
    return {
      available: true,
      enabled,
      paused,
      pausedByDismissal,
      failed: enabled && lastPassFailed,
      translating,
      showingOriginals,
      usage: sessionUsage,
      translatedCount: translatedNodeIds.size,
      pendingCount: pendingNodeIds.size
    };
  }

  function configureTranslation(message) {
    abandonRunIfSettingsChange(message);
    if (activeRun?.limitReached) {
      // This pass pauses as soon as its last request returns, which would undo
      // the start. Replace it, so the start gets a new allowance.
      abandonActiveRun();
    }
    const joinsActiveRun = activeRun !== null;
    translationCancelled = false;
    showingOriginals = false;
    applyTranslatedDisplayMode();
    targetLang = message.targetLang || targetLang;
    scrollTranslationEnabled = message.scrollTranslationEnabled ?? scrollTranslationEnabled;
    articleDetectionEnabled = message.articleDetectionEnabled ?? articleDetectionEnabled;
    if (!joinsActiveRun) {
      resetSession();
    }
    // A new run introduces itself with the full bar.
    setIndicatorCollapsed(false);
    enabled = true;
    paused = false;
    pausedByDismissal = false;
  }

  // Capture phase so scrolling inside overflow containers (docs sites, chat
  // panes, modals) retriggers translation too — `scroll` doesn't bubble, but
  // it is visible to a capture-phase listener on the document, which also
  // sees the document's own scroll event.
  document.addEventListener("scroll", scheduleScrollTranslation, { capture: true, passive: true });
  window.addEventListener("resize", scheduleScrollTranslation, { passive: true });
  window.addEventListener("pagehide", pauseForPageDismissal, { passive: true });
  // Navigating inside a single-page app earns a fresh token allowance; see
  // resetSessionIfPageChanged. Scrolling, by touch or by key, doesn't count.
  for (const type of ["click", "keydown"]) {
    document.addEventListener(type, (event) => {
      if (event.isTrusted && event.target !== indicatorHost && (type === "click" || event.key === "Enter")) {
        userInputSinceAllowance = true;
      }
    }, { capture: true, passive: true });
  }
  document.addEventListener("visibilitychange", () => {
    if (pageIsHidden()) {
      pauseForPageDismissal();
      return;
    }
    // Resume only a pause this script created on dismissal — a pause the user
    // chose stays until they lift it. translateWhenVisible defers through two
    // rAFs so the freshly foregrounded page lays out before collection runs.
    if (pausedByDismissal && enabled && paused && !translationCancelled) {
      pausedByDismissal = false;
      paused = false;
      if (lastPassFailed) {
        // The pass failed after the page was hidden. Keep its error on screen.
        scheduleScrollTranslation();
        return;
      }
      showIndicator("Translation active", "done");
      translateWhenVisible().catch((error) => {
        console.warn(error?.message || "Translation failed");
      });
    }
  });

  const mutationObserver = new MutationObserver((records) => {
    // Before the page repaints, and even while paused: a paragraph must never
    // show its old translation next to the site's new text. Polylens's own
    // writes end up here too, but match what it remembers writing.
    if (translatedNodeIds.size > 0) {
      releaseEditedNodes(textTouchedBy(records));
    }
    if (!enabled || paused) {
      return;
    }
    scheduleScrollTranslation();
  });

  function startMutationObserver() {
    const target = document.body || document.documentElement;
    if (!target) {
      return;
    }
    // `attributes` covers content revealed without DOM insertion — a <details>
    // opening, a `hidden` attribute removed, a class-toggled accordion or tab
    // panel — which previously stayed untranslated until the user happened to
    // scroll. `style` is deliberately excluded from the filter: animation-heavy
    // pages mutate it every frame and would keep the debounce hot forever.
    mutationObserver.observe(target, {
      childList: true,
      subtree: true,
      characterData: true,
      attributes: true,
      attributeFilter: ["hidden", "open", "aria-hidden", "class"]
    });
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", startMutationObserver, { once: true });
  } else {
    startMutationObserver();
  }

  window.addEventListener("popstate", scheduleScrollTranslation, { passive: true });

  if (globalThis.__POLYLENS_ENABLE_TEST_HOOKS__) {
    globalThis.__POLYLENS_TEST_HOOKS__ = {
      applySource,
      buildBlockSegment,
      buildNormalizedIndex,
      buildTemplateSegment,
      chunkSegments,
      ensurePersistedCacheLoaded,
      languagesMatch,
      collectUnmergedSources,
      restoreOriginals,
      runWithConcurrency,
      segmentNodeIds,
      sendMessageWithDeadline,
      testState: {
        isTranslatedNode(node) {
          const id = idByNode.get(node);
          return Boolean(id && translatedNodeIds.has(id));
        },
        nodeId,
        resetSession
      }
    };
  }

  browser.runtime.onMessage.addListener((message) => {
    switch (message?.type) {
      case "ping":
        return Promise.resolve({ ok: true });
      case "translateVisiblePage":
        configureTranslation(message);
        return translateWhenVisible({ byUser: true });
      case "startTranslateVisiblePage":
        configureTranslation(message);
        translateWhenVisible({ byUser: true }).catch((error) => {
          console.warn(error?.message || "Translation failed");
        });
        return Promise.resolve({ accepted: true, state: translationState() });
      case "getTranslationState":
        return Promise.resolve(translationState());
      case "restoreOriginals":
        return Promise.resolve(restoreOriginals());
      case "pauseScrollTranslation":
        if (enabled) {
          pauseTranslation();
        } else {
          paused = true;
        }
        return Promise.resolve({ paused: true });
      case "resumeScrollTranslation":
        abandonRunIfSettingsChange(message);
        translationCancelled = false;
        showingOriginals = false;
        applyTranslatedDisplayMode();
        enabled = true;
        paused = false;
        {
          const previousTargetLang = targetLang;
          const previousArticleDetection = articleDetectionEnabled;
          const previousScrollTranslation = scrollTranslationEnabled;
          targetLang = message.targetLang || targetLang;
          scrollTranslationEnabled = message.scrollTranslationEnabled ?? scrollTranslationEnabled;
          articleDetectionEnabled = message.articleDetectionEnabled ?? articleDetectionEnabled;
          if (
            previousTargetLang !== targetLang ||
            previousArticleDetection !== articleDetectionEnabled ||
            previousScrollTranslation !== scrollTranslationEnabled
          ) {
            resetSession();
          }
        }
        return translateWhenVisible({ byUser: true });
      default:
        return undefined;
    }
  });
})();
