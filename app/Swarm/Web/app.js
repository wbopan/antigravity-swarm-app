// Swarm WebKit main controller: Swift <-> JS bridge, Block.build / StepText
// parity with Transcript.swift, keyed incremental DOM patching, smart sticky
// bottom scrolling, and standalone demo mode.
"use strict";

(function () {
  const root = document.getElementById("root");
  const dock = document.getElementById("composer-dock");
  const dropRing = document.getElementById("drop-ring");
  const scrollBottomBtn = document.getElementById("scroll-bottom");
  const selectionReplyBtn = document.getElementById("selection-reply");
  const msgContextMenu = document.getElementById("msg-context-menu");

  const nativeHandler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.swarm;
  const esc = (s) => window.SwarmMarkdown.escapeHtml(s);
  const sym = (name, size = 18) =>
    `<span class="sym" style="--sym-url:url('symbols/${esc(name || "build")}.svg');--sym-size:${size}px"></span>`;

  // Exact transit-line color palette & hash from Theme.swift
  const METRO_LINES = [
    "rgb(230, 51, 41)",
    "rgb(0, 153, 212)",
    "rgb(250, 184, 0)",
    "rgb(43, 161, 89)",
    "rgb(143, 94, 163)",
    "rgb(237, 125, 15)",
    "rgb(237, 112, 166)",
    "rgb(0, 168, 158)",
  ];

  function metroColor(name) {
    let h = 7 >>> 0;
    for (const ch of String(name || "")) {
      h = (Math.imul(h, 31) + ch.codePointAt(0)) >>> 0;
    }
    return METRO_LINES[h % METRO_LINES.length];
  }

  window.SwarmTheme = { metro: metroColor };

  function postToSwift(message) {
    if (nativeHandler) {
      nativeHandler.postMessage(message);
    } else {
      window.__swarmSent = window.__swarmSent || [];
      window.__swarmSent.push(message);
    }
  }

  // ---- StepText & Block.build (1:1 parity with Transcript.swift) ------------

  const PRESENT_VERB = {
    Ran: "Running",
    Analyzed: "Reading",
    Edited: "Editing",
    Created: "Creating",
    Searched: "Searching",
    Posted: "Posting",
    Read: "Reading board",
    Waiting: "Waiting",
    Spawned: "Starting",
    Checked: "Checking",
    Listed: "Listing",
    Messaged: "Messaging",
    Started: "Starting",
  };

  function stepWaits(item) {
    if (typeof item.waits === "boolean") return item.waits;
    const t = item.tool;
    if (!t) return false;
    return t.name === "swarm_wait" || ["Waiting", "Timed", "Scheduled"].includes(t.verb || "");
  }

  function stepVerb(item, running) {
    if (item.kind === "thought") return "Thought";
    const t = item.tool;
    let v = (t && t.verb) || "";
    if (!v) return (t && t.name) || item.title || "Tool";
    if (v === "Analyzed") v = "Read";
    else if (v === "Read") v = "Read board";
    if (running) return PRESENT_VERB[(t && t.verb) || ""] || v;
    return v;
  }

  function stepSummary(item) {
    if (item.kind === "thought") {
      const first = String(item.text || "").split("\n")[0] || "";
      return first.replace(/\*\*/g, "");
    }
    if (item.tool && item.tool.verb === "Waiting") return "for board messages";
    return (item.tool && item.tool.summary) || item.detail || "";
  }

  function stepIcon(item) {
    if (item.icon) return item.icon;
    if (item.kind === "thought") return "lightbulb";
    return (item.tool && item.tool.icon) || "build";
  }

  function stepPhrase(item) {
    const m = (item.tool && item.tool.member) || item.member;
    if (m) return `Started ${m}`;
    const s = stepSummary(item);
    if (item.tool && item.tool.verb === "Read" && s.startsWith("board")) return `Read ${s}`;
    return s ? `${stepVerb(item, false)} ${s}` : stepVerb(item, false);
  }

  function stepDigest(items) {
    const tools = items.filter((it) => it.kind === "tool");
    if (!tools.length) return "Thought";
    if (tools.length <= 2) return tools.map(stepPhrase).join(", ");
    return `${tools.length} steps`;
  }

  function formatSpan(seconds) {
    const s = Math.round(seconds);
    if (s < 60) return `${s}s`;
    if (s < 3600) return s % 60 === 0 ? `${Math.floor(s / 60)}m` : `${Math.floor(s / 60)}m ${s % 60}s`;
    const h = Math.floor(s / 3600);
    const m = Math.floor((s % 3600) / 60);
    return m === 0 ? `${h}h` : `${h}h ${m}m`;
  }

  function workLabel(blocks, since) {
    const items = blocks.flatMap((b) => b.items);
    const tools = items.filter((it) => it.kind === "tool");
    if (tools.length >= 1 && tools.length <= 2) {
      return tools.map(stepPhrase).join(", ");
    }
    const times = items.map((it) => it.ts).filter((t) => typeof t === "number" && t > 0);
    const from = typeof since === "number" ? since : (times.length ? Math.min(...times) : null);
    const to = times.length ? Math.max(...times) : null;
    if (from !== null && to !== null && to - from >= 1) {
      return (tools.length === 0 ? "Thought for " : "Worked for ") + formatSpan(to - from);
    }
    return tools.length === 0 ? "Thought" : `${tools.length} steps`;
  }

  function formatNote(text) {
    const s = String(text || "");
    const idx = s.indexOf(" timer: Timer has expired");
    if (idx >= 0) return `Timer ended: ${s.slice(0, idx)}`;
    if (s.endsWith(" finished")) return `Background task finished: ${s.slice(0, -9)}`;
    return s;
  }

  function formatInbox(text) {
    return String(text || "").replace(
      /^You have just started\. Your assignment \(recorded on the board as #\d+ for @[^)]*\):\s*/,
      ""
    );
  }

  function formatClock(ts) {
    if (typeof ts !== "number" || !ts) return "";
    const d = new Date(ts * 1000);
    return `${String(d.getHours()).padStart(2, "0")}:${String(d.getMinutes()).padStart(2, "0")}`;
  }

  function stateName(st) {
    switch (st) {
      case "asking": return "Needs you";
      case "working": return "Working";
      case "waiting": return "Idle";
      default: return "Stopped";
    }
  }

  function normalizeItem(raw) {
    const item = Object.assign({}, raw);
    // Tolerate alternate role/kind shapes from bridge
    if (!item.kind && item.role) {
      item.kind = item.role === "assistant" ? "agent" : item.role;
    }
    if (item.tool == null && (item.kind === "tool" || item.member)) {
      if (item.title || item.detail || item.status || item.member) {
        item.tool = {
          name: item.title,
          summary: item.detail,
          status: item.status,
          member: item.member,
        };
      }
    }
    if (typeof item.ord !== "number") item.ord = 0;
    return item;
  }

  function buildBlocks(items, working) {
    const flat = [];
    let run = [];
    function flushRun() {
      if (!run.length) return;
      flat.push({
        type: "steps",
        id: `g:${run[0].id}`,
        items: run,
      });
      run = [];
    }

    for (const item of items) {
      switch (item.kind) {
        case "thought":
          run.push(item);
          break;
        case "tool": {
          const m = (item.tool && item.tool.member) || item.member;
          if (m) {
            flushRun();
            flat.push({ type: "member", id: item.id, item, items: [item] });
          } else {
            run.push(item);
          }
          break;
        }
        case "user":
          flushRun();
          flat.push({ type: "user", id: item.id, item, items: [item] });
          break;
        case "inbox":
          flushRun();
          flat.push({ type: "inbox", id: item.id, item, items: [item] });
          break;
        case "agent":
          flushRun();
          flat.push({ type: "agent", id: item.id, item, items: [item] });
          break;
        case "error":
          flushRun();
          flat.push({ type: "failure", id: item.id, item, items: [item] });
          break;
        default:
          // Notes (background task finished, timer ended, agy's system notices) show only when
          // asked for; hidden, the steps around them stay in one fold.
          if (!appState.display.showEvents) break;
          flushRun();
          flat.push({ type: "note", id: item.id, item, items: [item] });
          break;
      }
    }
    flushRun();

    const out = [];
    let turn = [];
    function fold(blocks) {
      if (!blocks.length) return;
      const firstId = blocks[0].items[0] ? blocks[0].items[0].id : blocks[0].id;
      out.push({
        type: "work",
        id: `w:${firstId}`,
        blocks,
        items: blocks.flatMap((b) => b.items),
      });
    }
    function closeTurn(live) {
      const cur = turn;
      turn = [];
      if (!cur.length) return;
      if (live) {
        // A turn still running keeps only the thinking going on now: the very last item. A thought
        // between two tool runs, even in the last block, is finished.
        cur.forEach((b, i) => {
          if (b.type !== "steps" || !appState.display.hideThinking) { out.push(b); return; }
          const lastBlock = i === cur.length - 1;
          const items = b.items.filter((it, j) => it.kind !== "thought" || (lastBlock && j === b.items.length - 1));
          if (items.length) out.push(items.length === b.items.length ? b : Object.assign({}, b, { items }));
        });
        return;
      }
      // Only thinking and tool runs fold away; agent text, new members,
      // failures and notes stay in the transcript in order. Finished
      // thinking can be left out altogether.
      let pending = [];
      for (const b of cur) {
        if (b.type === "steps") {
          if (appState.display.hideThinking) {
            const items = b.items.filter((it) => it.kind !== "thought");
            if (items.length) pending.push(items.length === b.items.length ? b : Object.assign({}, b, { items }));
            continue;
          }
          pending.push(b);
        } else {
          fold(pending);
          pending = [];
          out.push(b);
        }
      }
      fold(pending);
    }

    for (const block of flat) {
      if (block.type === "user" || block.type === "inbox") {
        closeTurn(false);
        out.push(block);
      } else {
        turn.push(block);
      }
    }
    closeTurn(Boolean(working));
    return out;
  }

  // ---- Application State ----------------------------------------------------

  const appState = {
    platform: "ios",
    screen: "none", // "chat" | "home" | "none"
    sessionId: null,
    title: "",
    working: false,
    question: null,
    readOnly: false,
    model: null,
    models: [],
    target: null,
    members: [],
    hasOlder: false,
    loading: false,
    error: null,
    itemsMap: new Map(),
    itemsOrder: [],
    // Display options from the conversation details (Swift UserDefaults)
    display: { showEvents: false, hideThinking: true },
    // Home state
    home: {
      mode: "chat",
      folders: [],
      selectedFolder: null,
      model: null,
      models: [],
      active: [],
      error: null,
    },
  };

  // Persistent UI states across incremental patches
  const openFolds = new Set();
  const expandedInboxes = new Set();
  const blockNodes = new Map(); // blockId -> { el, sig }
  let transcriptEl = null;
  let stickToBottom = true;
  let olderFill = { session: null, waitingFor: undefined, since: 0, pages: 0 };
  let isAutoScrolling = false;
  let lastBlocks = [];
  let pendingRenderRaf = 0;
  const reduceMotion = window.matchMedia("(prefers-reduced-motion: reduce)");

  function distanceFromBottom() {
    const doc = document.documentElement;
    return Math.max(0, doc.scrollHeight - (window.scrollY + window.innerHeight));
  }

  function updateScrollBottomButton() {
    const show = appState.screen === "chat" && !stickToBottom && distanceFromBottom() > 90;
    scrollBottomBtn.hidden = !show;
  }

  function scrollToBottom(smooth) {
    const top = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
    isAutoScrolling = true;
    window.scrollTo({ top, behavior: smooth ? "smooth" : "auto" });
    requestAnimationFrame(() => { isAutoScrolling = false; });
    stickToBottom = true;
    updateScrollBottomButton();
  }

  // Only a move up lets go of the bottom. Content that grows between a scroll to the bottom and its
  // scroll event (an image, the composer settling) leaves scrollY where it was and must not unstick.
  let lastScrollY = 0;
  window.addEventListener("scroll", () => {
    const y = window.scrollY;
    stickToBottom = distanceFromBottom() <= 60 || (stickToBottom && y >= lastScrollY - 1);
    lastScrollY = y;
    updateScrollBottomButton();
  }, { passive: true });

  window.addEventListener("resize", () => {
    if (appState.screen === "chat" && stickToBottom) scrollToBottom(false);
  });

  // Content that grows or shrinks after a render (images loading, a fold settling) keeps the
  // bottom in view, and the page is never left scrolled past its end.
  const contentObserver = new ResizeObserver(() => {
    if (appState.screen !== "chat") return;
    const max = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
    if (stickToBottom) scrollToBottom(false);
    else if (window.scrollY > max + 1) window.scrollTo(0, max);
  });
  // Border box: the bottom padding follows the composer's height, and a padding change alone must count too.
  contentObserver.observe(root, { box: "border-box" });

  scrollBottomBtn.addEventListener("click", () => scrollToBottom(true));

  const composer = window.SwarmComposer.create({
    dock,
    dropRing,
    post: postToSwift,
    getPlatform: () => appState.platform,
    getLastUserText: () => {
      for (let i = appState.itemsOrder.length - 1; i >= 0; i -= 1) {
        const it = appState.itemsOrder[i];
        if (it.kind === "user" && it.text) return it.text;
      }
      return "";
    },
    onHeightChange: () => {
      if (appState.screen === "chat" && stickToBottom) scrollToBottom(false);
    },
  });

  // ---- Block Renderers ------------------------------------------------------

  function renderStateGlyph(st, color) {
    if (st === "working") {
      return `<span class="state-glyph"><span class="spinner" style="--spin-color:${esc(color)}"></span></span>`;
    }
    if (st === "asking") {
      return `<span class="state-glyph"><span class="state-dot" style="background:var(--warn)"></span></span>`;
    }
    if (st === "waiting") {
      return `<span class="state-glyph"><span class="state-ring" style="--glyph-color:${esc(color)}"></span></span>`;
    }
    return `<span class="state-glyph"><span class="state-ring" style="--glyph-color:var(--ink3)"></span></span>`;
  }

  function resolveMediaUrl(url) {
    if (!url) return "";
    if (/^(swarm:|https?:|blob:|data:|demo\/)/i.test(url)) return url;
    if (url.startsWith("/v1/")) return `swarm://api${url}`;
    return url;
  }

  function renderStepRowHtml(item) {
    const running = Boolean(item.tool && item.tool.status === "running" && !stepWaits(item));
    const status = item.tool && item.tool.status;
    let right = "";
    if (running) {
      right = `<span class="step-state"><span class="spinner sm"></span></span>`;
    } else if (status === "failed") {
      right = `<span class="step-state failed">${sym("error", 15)}</span>`;
    } else if (status === "canceled") {
      right = `<span class="step-state canceled">${sym("block", 15)}</span>`;
    }
    return `<button class="step-row" type="button" data-open-step="${esc(item.id)}">` +
      `<span class="step-icon">${sym(stepIcon(item), 16)}</span>` +
      `<span class="step-verb">${esc(stepVerb(item, false))}</span>` +
      `<span class="step-summary${running ? " shimmer" : ""}">${esc(stepSummary(item))}</span>` +
      `${right}</button>`;
  }

  // A member's mark wherever its name appears. For now its color dot; the member icon replaces it later.
  function memberMarkHtml(member) {
    const color = member.color || metroColor(member.name);
    return `<span class="member-ref-dot" style="background:${esc(color)}" aria-hidden="true"></span>`;
  }

  // `name` in a message, when it names a member of this swarm, becomes a link to that member.
  window.SwarmMarkdown.inlineCode = (text) => {
    const name = text.trim();
    const member = name && appState.members.find((m) => m.name === name);
    const conv = member && (member.conversation || member.id);
    if (!conv) return null;
    return `<span class="member-ref" role="link" data-open-member="${esc(conv)}">` +
      `${memberMarkHtml(member)}<span class="member-ref-name">${esc(name)}</span></span>`;
  };
  // Message text renders again when the members change, so names turn into links as members arrive.
  function membersKey() {
    return appState.members.map((m) => `${m.name}:${m.conversation || m.id || ""}:${m.color || ""}`).join(",");
  }

  function renderMemberHtml(item) {
    const name = (item.tool && item.tool.member) || item.member || "";
    const member = appState.members.find((m) => m.name === name);
    const conv = member && (member.conversation || member.id);
    const color = (member && member.color) || metroColor(name);
    let line = "";
    if (member) {
      if (member.state === "working" && member.activity) line = member.activity;
      else if (member.lastPost && member.lastPost.text) line = member.lastPost.text.replace(/\n/g, " ");
      else line = stateName(member.state);
    }
    const hook = `<svg class="member-hook" viewBox="0 0 12 12" aria-hidden="true">` +
      `<path d="M2.5 1 V3.5 Q2.5 6.5 5.5 6.5 H10.5" fill="none" stroke="${esc(color)}" stroke-width="2" stroke-linecap="round"/></svg>`;
    return `<button class="member-line" type="button" data-open-member="${esc(conv || "")}" ${conv ? "" : "disabled"}>` +
      `${hook}<span class="member-name">${esc(name)}</span>` +
      `<span class="member-activity">${esc(line)}</span>` +
      `${member ? renderStateGlyph(member.state, color) : ""}</button>`;
  }

  function renderStepsInnerHtml(items, running, flat, blockId) {
    if (flat) {
      return items.map(renderStepRowHtml).join("");
    }
    const last = items[items.length - 1];
    let headline;
    if (running && last) {
      const s = stepSummary(last);
      headline = last.kind === "thought" ? (s || "Thinking") : (stepVerb(last, true) + (s ? " " + s : ""));
    } else {
      headline = stepDigest(items);
    }
    const isOpen = openFolds.has(blockId);
    return `<div class="fold-block${isOpen ? " open" : ""}" data-fold-id="${esc(blockId)}">` +
      `<button class="fold-trigger" type="button" data-toggle-fold="${esc(blockId)}">` +
      `${running && last ? sym(stepIcon(last), 16) : ""}` +
      `<span class="fold-label${running ? " shimmer" : ""}">${esc(headline)}</span>` +
      `</button>` +
      `<div class="fold-body">${items.map(renderStepRowHtml).join("")}</div></div>`;
  }

  function splitLeadingQuote(raw) {
    const text = String(raw || "").replace(/\r\n?/g, "\n");
    const lines = text.split("\n");
    if (!lines.length || !/^>\s?/.test(lines[0])) return { quote: "", body: text };
    let i = 0;
    const qLines = [];
    while (i < lines.length && /^>\s?/.test(lines[i])) {
      qLines.push(lines[i].replace(/^>\s?/, ""));
      i += 1;
    }
    while (i < lines.length && lines[i].trim() === "") i += 1;
    const quote = qLines.join("\n").trim();
    if (!quote) return { quote: "", body: text };
    return { quote, body: lines.slice(i).join("\n") };
  }

  function renderUserHtml(item) {
    const parts = [];
    const media = Array.isArray(item.media) ? item.media : [];
    const images = media.filter((m) => (m.mime || "").toLowerCase().startsWith("image/") || m.isImage);
    const nonImgMedia = media.filter((m) => !images.includes(m));
    const mediaNames = new Set(media.map((m) => m.name));
    const extraFiles = (Array.isArray(item.attachments) ? item.attachments : []).filter((n) => !mediaNames.has(n));

    if (images.length) {
      const cls = images.length === 1 ? "count-1" : (images.length === 2 ? "count-2" : "count-many");
      const fullUrls = images.map((m) => resolveMediaUrl(m.url || m.thumbUrl));
      parts.push(`<div class="user-media-grid ${cls}" data-media-urls="${esc(JSON.stringify(fullUrls))}">` +
        images.map((m, idx) => {
          const thumb = resolveMediaUrl(m.thumbUrl || m.url);
          return `<button class="user-media-tile" type="button" data-media-idx="${idx}" aria-label="${esc(m.name || "Image")}">` +
            `<img src="${esc(thumb)}" alt="${esc(m.name || "Image")}" loading="lazy"></button>`;
        }).join("") + `</div>`);
    }

    const fileChips = [...nonImgMedia.map((m) => m.name), ...extraFiles];
    if (fileChips.length) {
      parts.push(`<div class="user-files">${fileChips.map((name) =>
        `<span class="user-file-chip">${sym("attach_file", 15)}<span>${esc(name)}</span></span>`
      ).join("")}</div>`);
    }

    if (item.text) {
      const parsed = splitLeadingQuote(item.text);
      if (parsed.quote) {
        parts.push(`<div class="user-quote"><span class="user-quote-bar"></span>` +
          `<span class="user-quote-icon">${sym("reply", 14)}</span>` +
          `<span class="user-quote-text">${esc(parsed.quote)}</span></div>`);
      }
      if (parsed.body) {
        parts.push(`<div class="user-text">${esc(parsed.body)}</div>`);
      }
    }

    // Sending, queued and sent sit beside the last bubble, outside the layout, so a message
    // changing state never moves the transcript. A failed send keeps its own line for its buttons.
    let tag = "";
    if (item.local === "sending") tag = `<span class="spinner sm"></span>`;
    else if (item.queued) tag = "Queued";
    else if (item.live) tag = "Sent";
    if (tag && parts.length) {
      parts[parts.length - 1] = `<div class="user-tail">${parts[parts.length - 1]}` +
        `<div class="user-status overlay">${tag}</div></div>`;
    }
    if (item.local === "failed") {
      parts.push(`<div class="user-status is-failed">` +
        `${sym("error", 14)}<span>Not sent</span>` +
        `<button class="status-btn" type="button" data-retry="${esc(item.id)}">Retry</button>` +
        `<button class="status-btn muted" type="button" data-discard="${esc(item.id)}">Delete</button></div>`);
    }

    return `<div class="block-user${item.local === "sending" ? " is-sending" : ""}">${parts.join("")}</div>`;
  }

  function renderInboxHtml(item) {
    const body = formatInbox(item.text || "");
    const isLong = body.length > 260 || body.split("\n").length > 8;
    const isOpen = expandedInboxes.has(item.id);
    const who = String(item.sender || "").replace(/^@/, "");
    const sender = who ? `From ${who}` : "Assignment";
    const time = formatClock(item.ts);
    return `<div class="inbox-card">` +
      `<div class="inbox-head">${sym("robot_2", 17)}<span>${esc(sender)}</span>` +
      `${time ? `<span class="inbox-time">${esc(time)}</span>` : ""}</div>` +
      `<div class="inbox-body md${isLong && !isOpen ? " is-clamped" : ""}">${window.SwarmMarkdown.render(body)}</div>` +
      `${isLong && !isOpen ? `<button class="inbox-more" type="button" data-inbox-more="${esc(item.id)}">Show More</button>` : ""}` +
      `</div>`;
  }

  function renderBlockHtml(block, ctx) {
    switch (block.type) {
      case "user":
        return renderUserHtml(block.item);
      case "inbox":
        return renderInboxHtml(block.item);
      case "agent":
        return `<div class="agent-body md">${window.SwarmMarkdown.render(block.item.text || "")}</div>`;
      case "steps": {
        const running = (ctx.isLast && appState.working) ||
          block.items.some((it) => it.tool && it.tool.status === "running" && !stepWaits(it));
        return renderStepsInnerHtml(block.items, running, false, block.id);
      }
      case "work": {
        const label = workLabel(block.blocks, ctx.since);
        const isOpen = openFolds.has(block.id);
        const inner = block.blocks.map((b) => {
          if (b.type === "steps") return renderStepsInnerHtml(b.items, false, true, b.id);
          return renderBlockHtml(b, { isLast: false, since: null });
        }).join("");
        return `<div class="fold-block fold-work${isOpen ? " open" : ""}" data-fold-id="${esc(block.id)}">` +
          `<button class="fold-trigger" type="button" data-toggle-fold="${esc(block.id)}">` +
          `<span class="fold-label">${esc(label)}</span>` +
          `</button>` +
          `<div class="fold-body">${inner}</div></div>`;
      }
      case "member":
        return renderMemberHtml(block.item);
      case "note":
        return `<div class="block-note">${esc(formatNote(block.item.text))}</div>`;
      case "failure":
        return `<div class="block-failure">${sym("error", 16)}<span>${esc(block.item.text || "")}</span></div>`;
      default:
        return "";
    }
  }

  function blockSignature(block, ctx) {
    if (block.type === "user") {
      const it = block.item;
      return `u:${it.text || ""}|${it.local || ""}|${it.queued ? 1 : 0}|${it.live ? 1 : 0}|${JSON.stringify(it.media || [])}|${JSON.stringify(it.attachments || [])}`;
    }
    if (block.type === "agent") {
      return `a:${block.item.text || ""}|${block.item.live ? 1 : 0}|${membersKey()}`;
    }
    if (block.type === "inbox") {
      return `i:${block.item.text || ""}|${block.item.sender || ""}|${expandedInboxes.has(block.id) ? 1 : 0}|${membersKey()}`;
    }
    if (block.type === "member") {
      const name = (block.item.tool && block.item.tool.member) || block.item.member || "";
      const m = appState.members.find((x) => x.name === name);
      return `m:${name}|${m ? `${m.state}:${m.activity || ""}:${m.conversation || ""}:${m.lastPost ? m.lastPost.seq : ""}` : ""}`;
    }
    if (block.type === "steps") {
      const running = (ctx.isLast && appState.working) ? 1 : 0;
      return `s:${running}|${openFolds.has(block.id) ? 1 : 0}|${block.items.map((it) => `${it.id}:${it.tool ? `${it.tool.status}:${it.tool.summary}` : (it.text || "").slice(0, 40)}`).join(";")}`;
    }
    if (block.type === "work") {
      return `w:${ctx.since || ""}|${openFolds.has(block.id) ? 1 : 0}|${block.blocks.map((b) => blockSignature(b, { isLast: false, since: null })).join(";")}`;
    }
    return `${block.type}:${block.item ? block.item.text || "" : ""}`;
  }

  // ---- Keyed Transcript Reconciliation --------------------------------------

  function ensureTranscriptShell() {
    if (transcriptEl && root.contains(transcriptEl)) return;
    blockNodes.clear();
    root.innerHTML = `<div class="transcript">` +
      `<div class="earlier-wrap" data-slot="earlier" hidden>` +
      `<button class="earlier-btn" type="button" data-load-older="1">Earlier messages</button></div>` +
      `<div class="transcript-blocks" data-slot="blocks" style="display:flex;flex-direction:column;gap:8px"></div>` +
      `<div data-slot="question" hidden></div>` +
      `<div class="working-tail" data-slot="working" hidden><span class="spinner"></span></div>` +
      `</div>`;
    transcriptEl = root.querySelector(".transcript");
  }

  function renderChat(opts) {
    const forceScrollBottom = Boolean(opts && opts.forceScrollBottom);
    const preservePrepend = Boolean(opts && opts.preservePrepend);

    if (appState.error && appState.itemsOrder.length === 0) {
      transcriptEl = null;
      blockNodes.clear();
      root.innerHTML = `<div class="empty-state">${sym("sync", 28)}` +
        `<div class="empty-title">Couldn't load</div>` +
        `<div class="empty-detail">${esc(appState.error)}</div></div>`;
      return;
    }

    if (appState.loading && appState.itemsOrder.length === 0) {
      transcriptEl = null;
      blockNodes.clear();
      root.innerHTML = `<div class="empty-state"><span class="spinner"></span></div>`;
      return;
    }

    const prevHeight = preservePrepend ? document.documentElement.scrollHeight : 0;
    const wasSticky = forceScrollBottom || stickToBottom;
    // Reading further up: keep the first visible block where it is on screen.
    const anchor = !wasSticky && !preservePrepend ? firstVisibleBlock() : null;
    const anchorTop = anchor ? anchor.getBoundingClientRect().top : 0;

    ensureTranscriptShell();
    // New blocks fade in, except on a fresh transcript or when older messages load above.
    const animate = blockNodes.size > 0 && !preservePrepend && !forceScrollBottom;

    const earlierSlot = transcriptEl.querySelector("[data-slot='earlier']");
    earlierSlot.hidden = !appState.hasOlder || fillingOlder();

    const blocksSlot = transcriptEl.querySelector("[data-slot='blocks']");
    const blocks = buildBlocks(appState.itemsOrder, appState.working);
    lastBlocks = blocks;

    const keepIds = new Set();
    // A block whose id changes but whose content doesn't (a sent message once stored, live text
    // once saved) keeps its element instead of disappearing and coming back.
    const nextIds = new Set(blocks.map((b) => b.id));
    const orphans = new Map();
    for (const [id, entry] of blockNodes.entries()) {
      if (!nextIds.has(id) && entry.key) orphans.set(entry.key, id);
    }
    let cursor = skipLeaving(blocksSlot.firstElementChild);

    for (let i = 0; i < blocks.length; i += 1) {
      const block = blocks[i];
      const since = i > 0 && blocks[i - 1].items.length ? blocks[i - 1].items[blocks[i - 1].items.length - 1].ts : null;
      const ctx = { isLast: i === blocks.length - 1, since };
      const sig = blockSignature(block, ctx);
      keepIds.add(block.id);

      const key = blockKey(block);
      let entry = blockNodes.get(block.id);
      if (!entry && key && orphans.has(key)) {
        const oldId = orphans.get(key);
        orphans.delete(key);
        entry = blockNodes.get(oldId);
        blockNodes.delete(oldId);
        blockNodes.set(block.id, entry);
        entry.el.dataset.blockId = block.id;
      }
      if (!entry) {
        const el = document.createElement("div");
        el.dataset.blockId = block.id;
        el.innerHTML = renderBlockHtml(block, ctx);
        if (animate) el.className = "fade-in";
        entry = { el, sig, key };
        blockNodes.set(block.id, entry);
      } else if (entry.sig !== sig) {
        entry.el.innerHTML = renderBlockHtml(block, ctx);
        entry.sig = sig;
        entry.key = key;
      }

      if (entry.el !== cursor) {
        blocksSlot.insertBefore(entry.el, cursor);
      } else {
        cursor = skipLeaving(cursor.nextElementSibling);
      }
    }

    for (const [id, entry] of blockNodes.entries()) {
      if (!keepIds.has(id)) {
        blockNodes.delete(id);
        // At the bottom a block goes at once: a collapse after the scroll to the bottom would leave
        // the page scrolled past its end, and iOS then lifts the fixed composer off the bottom.
        leave(entry.el, animate && !wasSticky && !anchorAbove(entry.el, anchor));
      }
    }

    // Question card
    const qSlot = transcriptEl.querySelector("[data-slot='question']");
    if (appState.question) {
      const q = appState.question;
      qSlot.hidden = false;
      qSlot.innerHTML = `<div class="question-card">` +
        `<div class="question-title">${esc(q.title || "")}</div>` +
        `<div class="question-options">${(q.options || []).map((o, idx) =>
          `<button class="question-btn${idx === 0 ? " primary" : ""}" type="button" data-answer-q="${esc(q.id)}" data-answer-v="${esc(o.id || o.value || o.name || "")}">${esc(o.name || o.label || "OK")}</button>`
        ).join("")}</div></div>`;
    } else {
      qSlot.hidden = true;
      qSlot.innerHTML = "";
    }

    // Working spinner tail (only when working, no question, and last block isn't steps)
    const wSlot = transcriptEl.querySelector("[data-slot='working']");
    const endsWithSteps = blocks.length > 0 && blocks[blocks.length - 1].type === "steps";
    wSlot.hidden = !(appState.working && !appState.question && !endsWithSteps);

    if (preservePrepend && !forceScrollBottom) {
      const delta = document.documentElement.scrollHeight - prevHeight;
      if (delta > 0) window.scrollBy(0, delta);
    } else if (wasSticky) {
      scrollToBottom(false);
    } else if (anchor && anchor.isConnected) {
      const delta = anchor.getBoundingClientRect().top - anchorTop;
      if (Math.abs(delta) >= 1) {
        isAutoScrolling = true;
        window.scrollBy(0, delta);
        requestAnimationFrame(() => { isAutoScrolling = false; });
      }
    }
    updateScrollBottomButton();
    fillOlder(earlierSlot);
  }

  // Earlier messages load by themselves while the transcript is shorter than two screens: folds and
  // hidden events can make a page of items look like almost nothing, and a button then is just a chore.
  // One request at a time (waiting until the first item changes), at most 12 pages per conversation.
  function fillingOlder() {
    return olderFill.session === appState.sessionId && olderFill.waitingFor !== undefined && Date.now() - olderFill.since < 8000;
  }
  function fillOlder(earlierSlot) {
    if (appState.screen !== "chat") return;
    if (olderFill.session !== appState.sessionId) olderFill = { session: appState.sessionId, waitingFor: undefined, since: 0, pages: 0 };
    const first = appState.itemsOrder[0] ? appState.itemsOrder[0].id : null;
    if (olderFill.waitingFor !== undefined && olderFill.waitingFor !== first) olderFill.waitingFor = undefined;
    const short = document.documentElement.scrollHeight < window.innerHeight * 2;
    if (appState.hasOlder && short && !fillingOlder() && olderFill.waitingFor === undefined && olderFill.pages < 12) {
      olderFill.waitingFor = first;
      olderFill.since = Date.now();
      olderFill.pages += 1;
      postToSwift({ action: "loadOlder", sessionId: appState.sessionId });
    }
    earlierSlot.hidden = !appState.hasOlder || fillingOlder();
  }

  // What a block shows, for recognizing the same message under a new id.
  function blockKey(block) {
    const it = block.item;
    if (!it) return null;
    if (block.type === "user") return `u:${it.text || ""}|${JSON.stringify(it.media || [])}`;
    if (block.type === "agent") return `a:${it.text || ""}`;
    if (block.type === "inbox") return `i:${it.sender || ""}|${it.text || ""}`;
    return null;
  }

  function skipLeaving(el) {
    while (el && el.classList.contains("leaving")) el = el.nextElementSibling;
    return el;
  }

  function firstVisibleBlock() {
    if (!transcriptEl) return null;
    const slot = transcriptEl.querySelector("[data-slot='blocks']");
    if (!slot) return null;
    for (const el of slot.children) {
      if (el.classList.contains("leaving")) continue;
      if (el.getBoundingClientRect().bottom > 0) return el;
    }
    return null;
  }

  // True when el sits above the anchor block, where an animated collapse would move what is read.
  function anchorAbove(el, anchor) {
    return Boolean(anchor && (el.compareDocumentPosition(anchor) & Node.DOCUMENT_POSITION_FOLLOWING));
  }

  // A removed block fades out and folds its height away, so nothing below it jumps.
  function leave(el, animated) {
    if (!animated || !el.isConnected || reduceMotion.matches) { el.remove(); return; }
    el.classList.remove("fade-in");
    el.classList.add("leaving");
    el.style.height = `${el.offsetHeight}px`;
    el.getBoundingClientRect();
    el.style.height = "0px";
    el.style.marginTop = "-8px"; // the transcript's gap above it goes too
    el.style.opacity = "0";
    setTimeout(() => el.remove(), 260);
  }

  function scheduleChatRender(opts) {
    if (opts && (opts.forceScrollBottom || opts.preservePrepend)) {
      cancelAnimationFrame(pendingRenderRaf);
      pendingRenderRaf = 0;
      renderChat(opts);
      return;
    }
    if (pendingRenderRaf) return;
    pendingRenderRaf = requestAnimationFrame(() => {
      pendingRenderRaf = 0;
      if (appState.screen === "chat") renderChat();
    });
  }

  // ---- Home View ------------------------------------------------------------

  function renderHome() {
    transcriptEl = null;
    blockNodes.clear();
    scrollBottomBtn.hidden = true;

    const active = appState.home.active || [];
    const activeHtml = active.length
      ? `<div class="home-active">${active.map((s) =>
          `<button class="home-active-row" type="button" data-open-session="${esc(s.id)}">` +
          `${renderStateGlyph(s.waitingOnYou ? "asking" : (s.working ? "working" : "waiting"), "var(--ink3)")}` +
          `<span class="home-active-text"><span class="home-active-title">${esc(s.title || "")}</span>` +
          `${s.preview ? `<span class="home-active-sub">${esc(s.preview)}</span>` : ""}</span></button>`
        ).join("")}</div>`
      : "";

    const errorHtml = appState.home.error
      ? `<div class="home-error">${esc(appState.home.error)}</div>`
      : "";

    root.innerHTML = `<div class="home-view"><h1 class="home-title">What are we working on?</h1>${activeHtml}${errorHtml}</div>`;
    window.scrollTo(0, 0);
  }

  // ---- Event Delegation on Transcript & Home --------------------------------

  root.addEventListener("click", (e) => {
    // Copy code block
    const copyBtn = e.target.closest("[data-copy-code]");
    if (copyBtn) {
      const codeEl = copyBtn.closest(".md-code") && copyBtn.closest(".md-code").querySelector("pre code");
      const text = codeEl ? codeEl.textContent || "" : "";
      postToSwift({ action: "copyText", text });
      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(text).catch(() => {});
      }
      copyBtn.classList.add("copied");
      const label = copyBtn.querySelector("span:last-child");
      if (label) label.textContent = "Copied";
      setTimeout(() => {
        copyBtn.classList.remove("copied");
        if (label) label.textContent = "Copy";
      }, 1400);
      return;
    }

    // Fold toggle
    const foldBtn = e.target.closest("[data-toggle-fold]");
    if (foldBtn) {
      const id = foldBtn.dataset.toggleFold;
      const box = foldBtn.closest(".fold-block");
      if (openFolds.has(id)) {
        openFolds.delete(id);
        if (box) box.classList.remove("open");
      } else {
        openFolds.add(id);
        if (box) box.classList.add("open");
      }
      // Keep signature synced so subsequent patches preserve toggle state
      const entry = blockNodes.get(id);
      if (entry) entry.sig = "";
      return;
    }

    // Step detail sheet
    const stepBtn = e.target.closest("[data-open-step]");
    if (stepBtn) {
      postToSwift({ action: "openStep", itemId: stepBtn.dataset.openStep });
      return;
    }

    // Open member / active session
    const sessionBtn = e.target.closest("[data-open-session]");
    if (sessionBtn && sessionBtn.dataset.openSession) {
      postToSwift({ action: "openSession", sessionId: sessionBtn.dataset.openSession });
      return;
    }
    const memberBtn = e.target.closest("[data-open-member]");
    if (memberBtn && !memberBtn.disabled && memberBtn.dataset.openMember) {
      postToSwift({ action: "openMember", sessionId: memberBtn.dataset.openMember });
      return;
    }

    // Image thumbnail preview
    const mediaBtn = e.target.closest("[data-media-idx]");
    if (mediaBtn) {
      const grid = mediaBtn.closest("[data-media-urls]");
      if (grid) {
        try {
          const urls = JSON.parse(grid.dataset.mediaUrls || "[]");
          postToSwift({ action: "previewImage", urls, index: Number(mediaBtn.dataset.mediaIdx) || 0 });
        } catch (_) {}
      }
      return;
    }

    // Inbox expand
    const inboxMore = e.target.closest("[data-inbox-more]");
    if (inboxMore) {
      expandedInboxes.add(inboxMore.dataset.inboxMore);
      scheduleChatRender();
      return;
    }

    // Retry / Discard failed user message
    const retryBtn = e.target.closest("[data-retry]");
    if (retryBtn) {
      postToSwift({ action: "retry", itemId: retryBtn.dataset.retry });
      return;
    }
    const discardBtn = e.target.closest("[data-discard]");
    if (discardBtn) {
      postToSwift({ action: "discard", itemId: discardBtn.dataset.discard });
      return;
    }

    // Earlier messages
    const olderBtn = e.target.closest("[data-load-older]");
    if (olderBtn) {
      postToSwift({ action: "loadOlder", sessionId: appState.sessionId });
      return;
    }

    // Question card answer
    const ansBtn = e.target.closest("[data-answer-q]");
    if (ansBtn) {
      postToSwift({ action: "answer", questionId: ansBtn.dataset.answerQ, value: ansBtn.dataset.answerV });
    }
  });

  // ---- Selection Floating Reply Pill & Context Menu -------------------------

  const MSG_SELECTABLE_SELECTOR = ".agent-body, .user-text, .user-quote-text, .inbox-body, .question-title, .block-user, .inbox-card";
  const MSG_CONTEXT_SELECTOR = ".block-user, .agent-body, .inbox-card";

  let lastCanReplySent = false;
  let lastValidSelectionText = "";
  let selectionRaf = 0;
  let activeContextText = "";
  let contextMenuScrollY = 0;

  function clampNum(v, lo, hi) {
    return Math.min(Math.max(v, lo), Math.max(lo, hi));
  }

  function trimSelectionText(raw) {
    const lines = String(raw || "").replace(/\r\n?/g, "\n").split("\n");
    while (lines.length && lines[0].trim() === "") lines.shift();
    while (lines.length && lines[lines.length - 1].trim() === "") lines.pop();
    return lines.join("\n").trim();
  }

  function elementOf(node) {
    if (!node) return null;
    return node.nodeType === 1 ? node : node.parentElement;
  }

  function getMessageSelection() {
    if (appState.screen !== "chat" || appState.readOnly) return null;
    const sel = window.getSelection();
    if (!sel || sel.isCollapsed || sel.rangeCount === 0) return null;
    const text = trimSelectionText(sel.toString());
    if (!text) return null;

    const range = sel.getRangeAt(0);
    const startEl = elementOf(range.startContainer);
    const endEl = elementOf(range.endContainer);
    if (!startEl || !endEl) return null;
    if (startEl.closest("#composer-dock, .composer-input, .md-code-head") ||
        endEl.closest("#composer-dock, .composer-input, .md-code-head")) {
      return null;
    }
    if (!startEl.closest("#root") || !endEl.closest("#root")) return null;
    if (!startEl.closest(MSG_SELECTABLE_SELECTOR) && !endEl.closest(MSG_SELECTABLE_SELECTOR)) return null;

    const rect = range.getBoundingClientRect();
    if (!rect || (rect.width === 0 && rect.height === 0)) return null;
    if (rect.bottom < 0 || rect.top > window.innerHeight) return null;
    return { text, rect };
  }

  function syncNativeSelectionState(canReply) {
    if (canReply === lastCanReplySent) return;
    lastCanReplySent = canReply;
    postToSwift({ action: "selectionState", canReply });
  }

  function hideSelectionPill() {
    if (!selectionReplyBtn) return;
    selectionReplyBtn.classList.remove("visible");
    selectionReplyBtn.hidden = true;
  }

  function hideContextMenu() {
    if (!msgContextMenu) return;
    msgContextMenu.hidden = true;
    msgContextMenu.innerHTML = "";
    activeContextText = "";
  }

  function positionSelectionPill(rect) {
    if (!selectionReplyBtn) return;
    selectionReplyBtn.hidden = false;
    const pillW = selectionReplyBtn.offsetWidth || 78;
    const pillH = selectionReplyBtn.offsetHeight || 32;
    const dockRect = dock.hidden ? null : dock.getBoundingClientRect();
    const bottomLimit = dockRect ? dockRect.top - 10 : window.innerHeight - 16;
    const topInset = parseFloat(getComputedStyle(document.documentElement).getPropertyValue("--inset-top")) || 0;
    const topLimit = topInset + 10;

    const isCoarse = appState.platform === "ios" ||
      (window.matchMedia && window.matchMedia("(pointer: coarse)").matches);

    const aboveTop = rect.top - pillH - 8;
    const belowTop = rect.bottom + (isCoarse ? 10 : 8);

    let top;
    if (isCoarse) {
      // On iOS touch, the native callout appears above the selection; prefer below to avoid overlap.
      top = (belowTop + pillH <= bottomLimit) ? belowTop : Math.max(topLimit, aboveTop);
    } else {
      top = (aboveTop >= topLimit) ? aboveTop : Math.min(bottomLimit - pillH, belowTop);
    }
    top = clampNum(top, topLimit, Math.max(topLimit, bottomLimit - pillH));
    const left = clampNum(rect.left + rect.width / 2 - pillW / 2, 12, window.innerWidth - pillW - 12);

    selectionReplyBtn.style.left = `${Math.round(left)}px`;
    selectionReplyBtn.style.top = `${Math.round(top)}px`;
    selectionReplyBtn.classList.add("visible");
  }

  function syncSelectionUI() {
    selectionRaf = 0;
    const info = getMessageSelection();
    syncNativeSelectionState(Boolean(info));
    if (!info) {
      hideSelectionPill();
      return;
    }
    lastValidSelectionText = info.text;
    // Keep floating pill hidden while our custom context menu is visible
    if (msgContextMenu && !msgContextMenu.hidden) {
      hideSelectionPill();
      return;
    }
    positionSelectionPill(info.rect);
  }

  function scheduleSelectionSync() {
    if (selectionRaf) return;
    selectionRaf = requestAnimationFrame(syncSelectionUI);
  }

  function applyQuoteReply(explicitText) {
    const info = getMessageSelection();
    const text = trimSelectionText(explicitText || (info && info.text) || lastValidSelectionText);
    hideSelectionPill();
    hideContextMenu();
    syncNativeSelectionState(false);
    lastValidSelectionText = "";
    const sel = window.getSelection();
    if (sel && !sel.isCollapsed) sel.removeAllRanges();
    if (!text || appState.screen !== "chat" || appState.readOnly) return;
    composer.setQuote(text);
    composer.focus();
  }

  function extractMessageText(msgEl) {
    if (!msgEl) return "";
    if (msgEl.classList.contains("block-user")) {
      const bodyEl = msgEl.querySelector(".user-text");
      if (bodyEl) return trimSelectionText(bodyEl.innerText || bodyEl.textContent || "");
      const quoteEl = msgEl.querySelector(".user-quote-text");
      return quoteEl ? trimSelectionText(quoteEl.innerText || quoteEl.textContent || "") : "";
    }
    if (msgEl.classList.contains("inbox-card")) {
      const bodyEl = msgEl.querySelector(".inbox-body");
      return bodyEl ? trimSelectionText(bodyEl.innerText || bodyEl.textContent || "") : "";
    }
    // Agent message: clone and drop code block headers ("swift / Copy") so copied/quoted text is clean
    const clone = msgEl.cloneNode(true);
    clone.querySelectorAll(".md-code-head").forEach((n) => n.remove());
    return trimSelectionText(clone.innerText || clone.textContent || "");
  }

  function showContextMenu(x, y, text) {
    if (!msgContextMenu || !text) return;
    activeContextText = text;
    const items = [];
    if (appState.screen === "chat" && !appState.readOnly) {
      items.push(`<button class="pop-item" type="button" role="menuitem" data-ctx-action="reply">` +
        `${sym("reply", 16)}<span class="pop-item-label">Reply</span></button>`);
    }
    items.push(`<button class="pop-item" type="button" role="menuitem" data-ctx-action="copy">` +
      `${sym("content_copy", 16)}<span class="pop-item-label">Copy</span></button>`);

    msgContextMenu.innerHTML = items.join("");
    msgContextMenu.hidden = false;
    contextMenuScrollY = window.scrollY;
    hideSelectionPill();

    const menuW = msgContextMenu.offsetWidth || 150;
    const menuH = msgContextMenu.offsetHeight || 76;
    const left = clampNum(x, 10, window.innerWidth - menuW - 10);
    const top = clampNum(y, 10, window.innerHeight - menuH - 10);
    msgContextMenu.style.left = `${Math.round(left)}px`;
    msgContextMenu.style.top = `${Math.round(top)}px`;
  }

  if (selectionReplyBtn) {
    const keepSelection = (e) => e.preventDefault();
    selectionReplyBtn.addEventListener("mousedown", keepSelection);
    selectionReplyBtn.addEventListener("pointerdown", keepSelection);
    selectionReplyBtn.addEventListener("click", (e) => {
      e.stopPropagation();
      applyQuoteReply();
    });
  }

  if (msgContextMenu) {
    msgContextMenu.addEventListener("mousedown", (e) => e.preventDefault());
    msgContextMenu.addEventListener("click", (e) => {
      const btn = e.target.closest("[data-ctx-action]");
      if (!btn) return;
      const action = btn.dataset.ctxAction;
      const text = activeContextText;
      hideContextMenu();
      if (action === "reply") {
        applyQuoteReply(text);
      } else if (action === "copy" && text) {
        postToSwift({ action: "copyText", text });
        if (navigator.clipboard && navigator.clipboard.writeText) {
          navigator.clipboard.writeText(text).catch(() => {});
        }
      }
    });
  }

  document.addEventListener("selectionchange", scheduleSelectionSync);
  document.addEventListener("mouseup", scheduleSelectionSync);
  document.addEventListener("keyup", scheduleSelectionSync);

  document.addEventListener("mousedown", (e) => {
    if (msgContextMenu && !msgContextMenu.hidden && !e.target.closest("#msg-context-menu")) {
      hideContextMenu();
    }
    if (selectionReplyBtn && !selectionReplyBtn.hidden && !e.target.closest("#selection-reply")) {
      // selectionchange will re-show if a new drag selection finishes
      hideSelectionPill();
    }
  });

  document.addEventListener("keydown", (e) => {
    if (e.key === "Escape") {
      if (msgContextMenu && !msgContextMenu.hidden) {
        hideContextMenu();
      }
      if (selectionReplyBtn && !selectionReplyBtn.hidden) {
        hideSelectionPill();
      }
    }
  });

  window.addEventListener("scroll", () => {
    if (isAutoScrolling) return;
    hideSelectionPill();
    if (msgContextMenu && !msgContextMenu.hidden && Math.abs(window.scrollY - contextMenuScrollY) > 6) {
      hideContextMenu();
    }
  }, { passive: true });

  window.addEventListener("blur", () => {
    hideSelectionPill();
    hideContextMenu();
  });

  // Context menu integration:
  // - Inside composer: keep native edit menu.
  // - Inside WKWebView with selected message text: keep native menu (SwarmWebView.buildMenu injects Reply).
  // - Right-click on unselected message bubble (or standalone browser): show Liquid Glass Reply/Copy menu.
  // - Blank area inside WKWebView: suppress WebKit Reload menu.
  document.addEventListener("contextmenu", (e) => {
    if (e.target.closest && e.target.closest(".composer-input")) return;
    const selInfo = getMessageSelection();
    if (nativeHandler && selInfo) {
      lastValidSelectionText = selInfo.text;
      syncNativeSelectionState(true);
      hideSelectionPill();
      return;
    }
    const msgEl = e.target.closest && e.target.closest(MSG_CONTEXT_SELECTOR);
    if (msgEl) {
      const text = selInfo ? selInfo.text : extractMessageText(msgEl);
      if (text) {
        e.preventDefault();
        showContextMenu(e.clientX, e.clientY, text);
        return;
      }
    }
    if (nativeHandler) e.preventDefault();
  });

  // ---- Swift -> JS Message Router -------------------------------------------

  function applySessionMeta(msg) {
    if (typeof msg.title === "string") appState.title = msg.title;
    if (typeof msg.isWorker === "boolean") appState.isWorker = msg.isWorker;
    if (typeof msg.readOnly === "boolean") appState.readOnly = msg.readOnly;
    if (typeof msg.hasOlder === "boolean") appState.hasOlder = msg.hasOlder;
    if (typeof msg.loading === "boolean") appState.loading = msg.loading;
    if ("error" in msg) appState.error = msg.error || null;
    if ("model" in msg) appState.model = msg.model || null;
    if (Array.isArray(msg.models)) appState.models = msg.models;
    if ("target" in msg) appState.target = msg.target || null;
    if (Array.isArray(msg.members)) appState.members = msg.members;

    // Support string state ("loading" | "working" | "asking" | "idle" | "error") and object state
    if (typeof msg.state === "string") {
      appState.loading = msg.state === "loading";
      if (typeof msg.working !== "boolean") appState.working = msg.state === "working";
    } else if (msg.state && typeof msg.state === "object") {
      if (typeof msg.state.working === "boolean") appState.working = msg.state.working;
      if ("question" in msg.state) appState.question = msg.state.question || null;
      if (msg.state.canSend === false) appState.readOnly = true;
      else if (msg.state.canSend === true && typeof msg.readOnly !== "boolean") appState.readOnly = false;
    }
    if (typeof msg.working === "boolean") appState.working = msg.working;
    if ("question" in msg) appState.question = msg.question || null;
  }

  function rebuildSortedItems() {
    appState.itemsOrder = Array.from(appState.itemsMap.values()).sort((a, b) => a.ord - b.ord);
  }

  function handleCommand(name, payload) {
    switch (name) {
      case "focus":
        composer.focus();
        break;
      case "openMenu":
        composer.openMenu(payload);
        break;
      case "submitQueue":
        composer.submit("queue");
        break;
      case "submitSteer":
        composer.submit("steer");
        break;
      case "clearDraft":
        composer.clearDraft();
        break;
      case "setTarget":
        appState.target = payload || null;
        composer.setTarget(appState.target);
        break;
      case "replySelection":
        applyQuoteReply(typeof payload === "string" ? payload : undefined);
        break;
      case "toggleFold": {
        const mode = typeof payload === "string" ? payload : (payload && payload.mode) || "toggleLatest";
        const foldables = lastBlocks.filter((b) => b.type === "work" || b.type === "steps");
        if (!foldables.length) break;
        if (mode === "expandAll") {
          for (const b of foldables) openFolds.add(b.id);
        } else if (mode === "collapseAll") {
          openFolds.clear();
        } else {
          const newest = foldables[foldables.length - 1];
          if (openFolds.has(newest.id)) openFolds.delete(newest.id);
          else openFolds.add(newest.id);
        }
        renderChat();
        break;
      }
      case "expandAll":
        handleCommand("toggleFold", "expandAll");
        break;
      case "collapseAll":
        handleCommand("toggleFold", "collapseAll");
        break;
      default:
        break;
    }
  }

  function receive(rawMsg) {
    const msg = typeof rawMsg === "string" ? JSON.parse(rawMsg) : rawMsg;
    if (!msg || typeof msg !== "object") return;

    switch (msg.type) {
      case "init":
        appState.platform = msg.platform === "mac" ? "mac" : "ios";
        document.documentElement.dataset.platform = appState.platform;
        if (msg.display) appState.display = Object.assign({}, appState.display, msg.display);
        break;

      case "display":
        appState.display = Object.assign({}, appState.display, msg.display || {});
        if (appState.screen === "chat") renderChat({});
        break;

      case "inset":
        if (typeof msg.top === "number") {
          document.documentElement.style.setProperty("--inset-top", `${msg.top}px`);
        }
        if (typeof msg.bottom === "number") {
          document.documentElement.style.setProperty("--inset-bottom", `${msg.bottom}px`);
        }
        break;

      case "setSession": {
        const changed = appState.screen !== "chat" || appState.sessionId !== msg.sessionId;
        appState.screen = "chat";
        appState.sessionId = msg.sessionId || null;
        appState.question = null;
        appState.error = null;
        appState.loading = false;
        applySessionMeta(msg);

        if (changed) {
          openFolds.clear();
          expandedInboxes.clear();
          blockNodes.clear();
          transcriptEl = null;
          stickToBottom = true;
          hideSelectionPill();
          hideContextMenu();
          syncNativeSelectionState(false);
          lastValidSelectionText = "";
        }

        const prevFirst = appState.itemsOrder[0] ? appState.itemsOrder[0].id : null;
        appState.itemsMap.clear();
        for (const raw of (msg.items || [])) {
          const it = normalizeItem(raw);
          appState.itemsMap.set(it.id, it);
        }
        rebuildSortedItems();
        const nextFirst = appState.itemsOrder[0] ? appState.itemsOrder[0].id : null;
        const prepended = !changed && prevFirst && nextFirst && prevFirst !== nextFirst;

        composer.configure({
          screen: "chat",
          sessionId: appState.sessionId,
          placeholder: msg.placeholder || (appState.isWorker && appState.title ? `Message ${appState.title}` : "Reply"),
          working: appState.working,
          sending: false,
          readOnly: appState.readOnly,
          model: appState.model,
          models: appState.models,
          target: appState.target,
        }, (changed && typeof msg.draft === "string") ? { draft: msg.draft } : undefined);

        renderChat({ forceScrollBottom: changed, preservePrepend: prepended });
        break;
      }

      case "patch": {
        if (appState.screen !== "chat") break;
        if (msg.sessionId && msg.sessionId !== appState.sessionId) break;
        applySessionMeta(msg);

        const prevFirst = appState.itemsOrder[0] ? appState.itemsOrder[0].id : null;
        if (Array.isArray(msg.remove)) {
          for (const id of msg.remove) appState.itemsMap.delete(id);
        }
        if (Array.isArray(msg.upsert)) {
          for (const raw of msg.upsert) {
            const it = normalizeItem(raw);
            appState.itemsMap.set(it.id, it);
          }
        }
        if ((msg.remove && msg.remove.length) || (msg.upsert && msg.upsert.length)) {
          rebuildSortedItems();
        }
        const nextFirst = appState.itemsOrder[0] ? appState.itemsOrder[0].id : null;
        const prepended = prevFirst && nextFirst && prevFirst !== nextFirst;

        composer.configure({
          screen: "chat",
          sessionId: appState.sessionId,
          working: appState.working,
          readOnly: appState.readOnly,
          model: appState.model,
          models: appState.models,
          target: appState.target,
        });

        scheduleChatRender({ preservePrepend: prepended });
        break;
      }

      case "setHome": {
        appState.screen = "home";
        appState.sessionId = null;
        hideSelectionPill();
        hideContextMenu();
        syncNativeSelectionState(false);
        lastValidSelectionText = "";
        const folderList = Array.isArray(msg.folderItems) && msg.folderItems.length
          ? msg.folderItems
          : (Array.isArray(msg.folders) ? msg.folders : []);
        appState.home = {
          mode: msg.mode === "swarm" ? "swarm" : "chat",
          folders: folderList,
          selectedFolder: msg.selectedFolder || null,
          model: msg.model || null,
          models: Array.isArray(msg.models) ? msg.models : [],
          active: Array.isArray(msg.active) ? msg.active : [],
          sending: Boolean(msg.sending),
          error: msg.error || null,
        };
        composer.configure({
          screen: "home",
          sessionId: null,
          working: false,
          sending: appState.home.sending,
          readOnly: false,
          model: appState.home.model,
          models: appState.home.models,
          target: null,
          homeMode: appState.home.mode,
          folders: appState.home.folders,
          selectedFolder: appState.home.selectedFolder,
          error: appState.home.error,
        });
        renderHome();
        break;
      }

      case "appendAttachments":
        composer.appendAttachments(msg.attachments || []);
        break;

      case "command":
        handleCommand(msg.name, msg.payload);
        break;

      default:
        break;
    }
  }

  window.SwarmChat = {
    receive,
    getState: () => ({
      platform: appState.platform,
      screen: appState.screen,
      sessionId: appState.sessionId,
      working: appState.working,
      openFolds: Array.from(openFolds),
      stickToBottom,
      itemCount: appState.itemsOrder.length,
      attachments: composer.getAttachments().length,
    }),
  };

  // Notify Swift or enter standalone preview mode
  if (nativeHandler) {
    postToSwift({ action: "ready" });
  } else {
    document.documentElement.classList.add("standalone");
    const params = new URLSearchParams(location.search);
    const platform = params.get("platform") || (window.innerWidth >= 700 ? "mac" : "ios");
    receive({ type: "init", platform });
    const demoName = params.get("demo") || "chat";
    if (demoName !== "none") {
      fetch(`demo/${demoName}.json`)
        .then((r) => r.json())
        .then((payload) => {
          if (Array.isArray(payload)) {
            for (const msg of payload) receive(msg);
          } else {
            receive(payload);
          }
        })
        .catch(() => {});
    }
  }
})();
