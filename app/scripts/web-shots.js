#!/usr/bin/env node
// Renders Swarm WebKit pages (apps/swarm/ios/Swarm/Web) with demo snapshots
// in light/dark across iPhone and Mac widths, and runs automated interaction
// tests (paste image compression, Enter steer / Shift+Enter newline / Cmd+Enter
// queue, fold persistence across incremental patch, sticky bottom scroll, and
// paced streaming text with a smooth bottom follow on iPhone and iPad widths, and TeX math).
//
//   node apps/swarm/ios/scripts/web-shots.js [output-dir]
"use strict";

const http = require("http");
const fs = require("fs");
const path = require("path");
const os = require("os");

function loadPlaywright() {
  try {
    return require("playwright");
  } catch (_) {}
  const npxRoot = path.join(os.homedir(), ".npm", "_npx");
  if (fs.existsSync(npxRoot)) {
    for (const entry of fs.readdirSync(npxRoot)) {
      const candidate = path.join(npxRoot, entry, "node_modules", "playwright");
      if (fs.existsSync(candidate)) return require(candidate);
    }
  }
  throw new Error("playwright module not found (set NODE_PATH or install playwright)");
}

const playwright = loadPlaywright();
const { chromium } = playwright;

const webRoot = path.resolve(__dirname, "../Swarm/Web");
const MIME = {
  ".html": "text/html; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".json": "application/json; charset=utf-8",
  ".svg": "image/svg+xml",
  ".png": "image/png",
  ".jpg": "image/jpeg",
};

function startServer() {
  return new Promise((resolve) => {
    const server = http.createServer((req, res) => {
      const pathname = decodeURIComponent(new URL(req.url, "http://127.0.0.1").pathname);
      const file = path.resolve(webRoot, pathname.replace(/^\/+/, ""));
      if (!file.startsWith(webRoot) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) {
        res.writeHead(404).end("Not found");
        return;
      }
      const ext = path.extname(file).toLowerCase();
      res.writeHead(200, { "content-type": MIME[ext] || "application/octet-stream" });
      fs.createReadStream(file).pipe(res);
    });
    server.listen(0, "127.0.0.1", () => resolve({ server, port: server.address().port }));
  });
}

function assert(cond, message) {
  if (!cond) throw new Error(`Assertion failed: ${message}`);
}

// The app's WKWebView has no CSS scroll anchoring; Chromium does, and would silently correct every
// jump the page itself causes. Scroll tests run without it.
async function webkitPage(browser, options) {
  const page = await browser.newPage(options);
  await page.addInitScript(() => {
    document.addEventListener("DOMContentLoaded", () => {
      const style = document.createElement("style");
      style.textContent = "* { overflow-anchor: none !important; }";
      document.head.appendChild(style);
    });
  });
  return page;
}

async function runScreenshots(browser, baseUrl, outDir) {
  fs.mkdirSync(outDir, { recursive: true });
  const cases = [
    { name: "chat-mac", demo: "chat", platform: "mac", width: 980, height: 820 },
    { name: "chat-iphone", demo: "chat", platform: "ios", width: 393, height: 852 },
    { name: "streaming-mac", demo: "streaming", platform: "mac", width: 980, height: 760 },
    { name: "home-mac", demo: "home", platform: "mac", width: 980, height: 760 },
    { name: "home-iphone", demo: "home", platform: "ios", width: 393, height: 852 },
  ];

  const errors = [];
  for (const c of cases) {
    for (const scheme of ["light", "dark"]) {
      const page = await browser.newPage({
        viewport: { width: c.width, height: c.height },
        colorScheme: scheme,
        deviceScaleFactor: 2,
      });
      page.on("pageerror", (e) => errors.push(`${c.name}-${scheme}: pageerror ${e.message}`));
      page.on("console", (m) => {
        if (m.type() === "error") errors.push(`${c.name}-${scheme}: console.error ${m.text()}`);
      });

      await page.goto(`${baseUrl}/index.html?demo=${c.demo}&platform=${c.platform}`, { waitUntil: "networkidle" });
      await page.waitForTimeout(250);

      // Ensure no horizontal page overflow
      const overflow = await page.evaluate(() => document.documentElement.scrollWidth > window.innerWidth + 1);
      assert(!overflow, `${c.name}-${scheme} horizontal overflow`);

      const file = path.join(outDir, `${c.name}-${scheme}.png`);
      await page.screenshot({ path: file });
      console.log("wrote", file);
      await page.close();
    }
  }

  // Dedicated quote-reply showcase shots (floating Reply pill + composer quote bar + quoted bubble)
  for (const scheme of ["light", "dark"]) {
    const page = await browser.newPage({
      viewport: { width: 980, height: 820 },
      colorScheme: scheme,
      deviceScaleFactor: 2,
    });
    page.on("pageerror", (e) => errors.push(`quote-reply-${scheme}: pageerror ${e.message}`));
    page.on("console", (m) => {
      if (m.type() === "error") errors.push(`quote-reply-${scheme}: console.error ${m.text()}`);
    });
    await page.goto(`${baseUrl}/index.html?demo=chat&platform=mac`, { waitUntil: "networkidle" });
    await page.waitForTimeout(200);
    await page.evaluate(() => {
      window.SwarmChat.receive({
        type: "patch",
        sessionId: "demo-chat-1",
        upsert: [{
          id: "s-demo-quote",
          ord: 99,
          kind: "user",
          text: "> Private Liquid Glass switch with @supports fallback\n\nLooks crisp, let's ship this in build 13.",
        }],
      });
    });
    await page.waitForTimeout(120);
    await page.evaluate(() => {
      window.SwarmChat.receive({
        type: "command",
        name: "replySelection",
        payload: "Everything inside the main column now scrolls on WKWebView.scrollView, allowing the native Liquid Glass header to sample real content.",
      });
    });
    await page.waitForFunction(() => /(^|\n)> /.test(document.querySelector(".composer-input").textContent), null, { timeout: 3000 });
    await page.waitForTimeout(120);
    // The chat stays pinned to the bottom while the composer has focus, so quote text that is on screen.
    await page.evaluate(() => {
      const onScreen = (el) => { const r = el.getBoundingClientRect(); return r.top > 0 && r.bottom < window.innerHeight - 200; };
      const all = [...document.querySelectorAll(".agent-body li.task-item span:last-child, .agent-body p")];
      const target = all.reverse().find(onScreen) || all[0];
      if (target) {
        const range = document.createRange();
        range.selectNodeContents(target);
        const sel = window.getSelection();
        sel.removeAllRanges();
        sel.addRange(range);
        document.dispatchEvent(new Event("selectionchange"));
      }
    });
    await page.waitForSelector("#selection-reply.visible", { timeout: 3000 });
    await page.waitForTimeout(180);
    const file = path.join(outDir, `quote-reply-mac-${scheme}.png`);
    await page.screenshot({ path: file });
    console.log("wrote", file);
    await page.close();
  }
  assert(errors.length === 0, `Errors during screenshots:\n${errors.join("\n")}`);
}

async function runInteractionTests(browser, baseUrl) {
  const page = await browser.newPage({
    viewport: { width: 980, height: 720 },
    colorScheme: "light",
    deviceScaleFactor: 2,
  });
  const errors = [];
  page.on("pageerror", (e) => errors.push(`pageerror: ${e.message}`));
  page.on("console", (m) => {
    if (m.type() === "error") errors.push(`console.error: ${m.text()}`);
  });

  await page.goto(`${baseUrl}/index.html?demo=chat&platform=mac`, { waitUntil: "networkidle" });
  await page.waitForTimeout(200);

  // 1. Enter = steer, Shift+Enter = newline, Cmd+Enter = queue
  const input = page.locator(".composer-input");
  await input.click();
  await page.keyboard.type("hello line 1");
  await page.keyboard.press("Shift+Enter");
  await page.keyboard.type("hello line 2");

  let sentCount = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "send").length);
  assert(sentCount === 0, "Shift+Enter must not submit");

  await page.keyboard.press("Enter");
  let sends = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "send"));
  assert(sends.length === 1, `Enter must submit once (got ${sends.length})`);
  assert(sends[0].mode === "steer", `Enter must send mode=steer (got ${sends[0].mode})`);
  assert(sends[0].text.includes("hello line 1") && sends[0].text.includes("hello line 2"), "Multiline text preserved");

  await page.keyboard.type("queued task");
  await page.keyboard.press("Meta+Enter");
  sends = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "send"));
  assert(sends.length === 2, `Cmd+Enter must submit (got ${sends.length})`);
  assert(sends[1].mode === "queue", `Cmd+Enter must send mode=queue (got ${sends[1].mode})`);

  // 2. Paste image triggers canvas compression (long edge <= 1600) and renders 56x56 thumbnail
  await page.evaluate(async () => {
    const canvas = document.createElement("canvas");
    canvas.width = 2400;
    canvas.height = 1200;
    const ctx = canvas.getContext("2d");
    ctx.fillStyle = "#007aff";
    ctx.fillRect(0, 0, 2400, 1200);
    const blob = await new Promise((r) => canvas.toBlob(r, "image/png"));
    const file = new File([blob], "screenshot.png", { type: "image/png" });
    const dt = new DataTransfer();
    dt.items.add(file);
    const evt = new ClipboardEvent("paste", { clipboardData: dt, bubbles: true, cancelable: true });
    document.querySelector(".composer-input").dispatchEvent(evt);
  });
  await page.waitForSelector(".att-thumb img", { timeout: 5000 });
  const thumbInfo = await page.evaluate(async () => {
    const img = document.querySelector(".att-thumb img");
    await img.decode();
    return { w: img.naturalWidth, h: img.naturalHeight, srcPrefix: img.src.slice(0, 24) };
  });
  assert(thumbInfo.w === 1600 && thumbInfo.h === 800, `Expected 1600x800 compressed image, got ${thumbInfo.w}x${thumbInfo.h}`);
  assert(thumbInfo.srcPrefix.startsWith("data:image/jpeg"), `Expected JPEG compression, got ${thumbInfo.srcPrefix}`);

  // Send image-only message (empty text)
  await page.click(".send-btn");
  sends = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "send"));
  assert(sends.length === 3 && sends[2].attachments.length === 1 && sends[2].attachments[0].dataBase64.length > 100, "Image-only send works");

  // 3. A finished turn's steps button and a running turn's live area open the Reasoning sheet for
  //    that turn, and no step folds open in the transcript.
  // No line under a finished turn: its steps are in the message menu.
  assert(await page.locator(".meta-host .turn-meta, .turn-meta-steps").count() === 0, "no footer line under a finished turn");
  await page.evaluate(() => { window.__swarmSent = []; });
  await page.locator(".agent-body").last().click({ button: "right" });
  await page.click('#msg-context-menu [data-ctx-action="reasoning"]');
  let reasoned = await page.evaluate(() => window.__swarmSent.filter((m) => m.action === "openReasoning").map((m) => m.fromId));
  assert(reasoned.length === 1 && reasoned[0], `the menu's steps item opens the turn: ${JSON.stringify(reasoned)}`);
  await page.evaluate(() => {
    window.SwarmChat.receive({
      type: "patch", sessionId: "demo-chat-1", state: "working",
      upsert: [
        { id: "u-live", ord: 9, kind: "user", text: "Go" },
        { id: "t-live", ord: 9.5, kind: "tool", tool: { name: "read_file", status: "running", icon: "description", act: ["Read", "Read"], detail: "app.js" } },
      ],
    });
  });
  await page.waitForTimeout(150);
  await page.evaluate(() => { window.__swarmSent = []; });
  await page.locator(".live-area").click();
  reasoned = await page.evaluate(() => window.__swarmSent.filter((m) => m.action === "openReasoning").map((m) => m.fromId));
  assert(reasoned.join() === "t-live", `the live area opens the running turn: ${JSON.stringify(reasoned)}`);

  // 4. Smart sticky bottom scroll: scrolling up prevents auto-scroll yank & keeps the reader's place
  await page.evaluate(() => {
    const items = [];
    for (let i = 20; i < 45; i += 1) {
      items.push({ id: `pad-${i}`, ord: i, kind: "agent", text: `Paragraph ${i}\n\nLine two of message ${i} to ensure scrollable height.` });
    }
    window.SwarmChat.receive({ type: "patch", sessionId: "demo-chat-1", upsert: items });
  });
  await page.waitForTimeout(120);

  // A finger scrolls (the page only lets go of the bottom for the reader, not for any scroll).
  await page.evaluate(() => { window.dispatchEvent(new Event("touchstart")); window.scrollTo(0, 0); });
  await page.waitForTimeout(30);
  await page.evaluate(() => window.dispatchEvent(new Event("touchend")));
  await page.waitForTimeout(120);
  const yBefore = await page.evaluate(() => window.scrollY);
  assert(yBefore === 0, "Scrolled to top");
  assert(await page.locator("#scroll-bottom").count() === 0, "No jump-to-bottom button");

  await page.evaluate(() => {
    window.SwarmChat.receive({
      type: "patch",
      sessionId: "demo-chat-1",
      upsert: [{ id: "pad-46", ord: 46, kind: "agent", live: true, text: "Another streamed chunk while user reads history." }],
    });
  });
  await page.waitForTimeout(120);
  const yAfter = await page.evaluate(() => window.scrollY);
  assert(yAfter === 0, `Patch must not yank scroll when user scrolled up (scrollY=${yAfter})`);

  // Scrolling back to the end re-sticks to bottom
  await page.evaluate(() => {
    window.dispatchEvent(new Event("touchstart"));
    window.scrollTo(0, document.documentElement.scrollHeight);
    window.dispatchEvent(new Event("touchend"));
  });
  await page.waitForFunction(
    () => Math.max(0, document.documentElement.scrollHeight - (window.scrollY + window.innerHeight)) <= 60,
    null,
    { timeout: 3000 }
  );

  // 5. Code copy button emits copyText action
  await page.locator("[data-copy-code]").first().click();
  const copies = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "copyText"));
  assert(copies.length === 1 && copies[0].text.includes("_setUseSystemAppearance"), "Code copy sends copyText");

  // 6. Native typography, selectability, and cursor invariants
  const styles = await page.evaluate(() => {
    const cs = (sel) => getComputedStyle(document.querySelector(sel));
    const body = cs("body");
    const btn = cs(".send-btn");
    const agent = cs(".agent-body");
    const user = cs(".user-text");
    const codeHead = cs(".md-code-head");
    const composer = cs(".composer-input");
    return {
      bodySelect: body.userSelect,
      btnSelect: btn.userSelect,
      btnCursor: btn.cursor,
      agentSelect: agent.userSelect,
      agentCursor: agent.cursor,
      userSelect: user.userSelect,
      codeHeadSelect: codeHead.userSelect,
      composerSelect: composer.userSelect,
    };
  });
  assert(styles.bodySelect === "none", `body userSelect should be none (got ${styles.bodySelect})`);
  assert(styles.btnSelect === "none", `button userSelect should be none (got ${styles.btnSelect})`);
  assert(styles.btnCursor === "default", `button cursor should be default (got ${styles.btnCursor})`);
  assert(styles.agentSelect === "text", `agent-body userSelect should be text (got ${styles.agentSelect})`);
  assert(styles.agentCursor === "text", `agent-body cursor should be text (got ${styles.agentCursor})`);
  assert(styles.userSelect === "text", `user-text userSelect should be text (got ${styles.userSelect})`);
  assert(styles.codeHeadSelect === "none", `md-code-head userSelect should be none (got ${styles.codeHeadSelect})`);
  assert(styles.composerSelect === "text", `composer-input userSelect should be text (got ${styles.composerSelect})`);

  // 7. Draft isolation across screen switches, loadOlder preservation, and Home submit error retention
  await input.click();
  await page.keyboard.type("unsent chat draft");
  // Same-session setSession (e.g. loadOlder) must NOT clobber in-progress input
  await page.evaluate(() => {
    window.SwarmChat.receive({
      type: "setSession",
      sessionId: "demo-chat-1",
      state: "idle",
      draft: "stale draft from Swift",
      items: [{ id: "s1", ord: 1, kind: "user", text: "Earlier item" }],
    });
  });
  const textAfterLoadOlder = await page.evaluate(() => document.querySelector(".composer-input").textContent);
  assert(textAfterLoadOlder === "unsent chat draft", `loadOlder clobbered input: "${textAfterLoadOlder}"`);

  // Switching to Home within 150ms flushes old chat draft and clears input (no leak)
  await page.evaluate(() => {
    window.__swarmSent = [];
    window.SwarmChat.receive({
      type: "setHome",
      mode: "chat",
      folders: ["/Users/developer/Projects/agentix"],
      selectedFolder: "/Users/developer/Projects/agentix",
      model: "claude-opus-5",
      models: [{ id: "claude-opus-5", name: "Claude Opus 5" }],
    });
  });
  const homeInputAfterSwitch = await page.evaluate(() => document.querySelector(".composer-input").textContent);
  assert(homeInputAfterSwitch === "", `Old chat draft leaked into Home: "${homeInputAfterSwitch}"`);
  await page.waitForTimeout(200);
  const flushedDrafts = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "draftChanged"));
  assert(flushedDrafts.length === 1 && flushedDrafts[0].sessionId === "demo-chat-1" && flushedDrafts[0].text === "unsent chat draft",
    `Expected single clean flush for old session (got ${JSON.stringify(flushedDrafts)})`);

  // Home submit retains draft & attachments on failure, prevents double submit, clears on clearDraft
  await page.locator(".composer-input").click();
  await page.keyboard.type("new swarm prompt");
  await page.keyboard.press("Enter");
  await page.keyboard.press("Enter"); // Must be ignored while sending
  const homeCreates = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "createSession"));
  assert(homeCreates.length === 1, `Home double-submit not blocked (got ${homeCreates.length})`);
  const retainedText = await page.evaluate(() => document.querySelector(".composer-input").textContent);
  assert(retainedText === "new swarm prompt", `Home submit cleared text before Swift confirmed: "${retainedText}"`);
  await page.evaluate(() => {
    window.SwarmChat.receive({
      type: "setHome",
      mode: "chat",
      folders: ["/Users/developer/Projects/agentix"],
      selectedFolder: "/Users/developer/Projects/agentix",
      model: "claude-opus-5",
      models: [{ id: "claude-opus-5", name: "Claude Opus 5" }],
      sending: false,
      error: "Network unavailable",
    });
  });
  assert((await page.evaluate(() => document.querySelector(".composer-input").textContent)) === "new swarm prompt", "Draft kept after Home error");
  await page.evaluate(() => window.SwarmChat.receive({ type: "command", name: "clearDraft" }));
  assert((await page.evaluate(() => document.querySelector(".composer-input").textContent)) === "", "clearDraft empties Home input");

  // 7b. macOS Control-key text bindings in the composer
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=mac`, { waitUntil: "networkidle" });
  await page.click(".composer-input");
  await page.evaluate(() => { document.querySelector(".composer-input").textContent = ""; });
  await page.keyboard.type("hello world");
  const composerText = () => page.evaluate(() => document.querySelector(".composer-input").innerText);
  await page.keyboard.press("Control+a");
  await page.keyboard.type("X");
  await page.keyboard.press("Control+e");
  await page.keyboard.type("Y");
  assert((await composerText()) === "Xhello worldY", "Ctrl-A / Ctrl-E move to line start and end");
  await page.keyboard.press("Control+a");
  await page.keyboard.press("Control+f");
  await page.keyboard.press("Control+k");
  assert((await composerText()) === "X", "Ctrl-K kills to line end");
  await page.keyboard.press("Control+y");
  await page.keyboard.press("Control+b");
  await page.keyboard.press("Control+h");
  await page.keyboard.press("Control+d");
  assert((await composerText()) === "Xhello worl", "Ctrl-Y yanks; Ctrl-B, Ctrl-H, Ctrl-D edit");
  // With no menu open, Ctrl-P and Ctrl-N move the caret a line (with a menu they move its selection).
  await page.evaluate(() => { document.querySelector(".composer-input").textContent = ""; });
  await page.keyboard.type("one");
  await page.keyboard.press("Shift+Enter");
  await page.keyboard.type("two");
  await page.keyboard.press("Control+p");
  await page.keyboard.type("X");
  await page.keyboard.press("Control+n");
  await page.keyboard.type("Y");
  assert((await composerText()).replace(/\n+/g, "|") === "oneX|twoY", `Ctrl-P / Ctrl-N move a line: ${JSON.stringify(await composerText())}`);
  await page.evaluate(() => { document.querySelector(".composer-input").textContent = ""; });

  // 8. Selection floating Reply pill, Composer quote bar, blockquote send, UserBubble quote, & right-click Reply
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=mac`, { waitUntil: "networkidle" });
  await page.waitForTimeout(200);
  await page.evaluate(() => { window.__swarmSent = []; });

  // Select text inside a visible agent element (scroll as a reader first so Build 47 scroll anchoring keeps it in view)
  await page.evaluate(() => {
    const bodies = document.querySelectorAll(".agent-body");
    const p = bodies[bodies.length - 1].querySelector("p");
    window.dispatchEvent(new Event("wheel"));
    p.scrollIntoView({ block: "center" });
  });
  await page.waitForTimeout(80);
  await page.evaluate(() => {
    const bodies = document.querySelectorAll(".agent-body");
    const p = bodies[bodies.length - 1].querySelector("p");
    const range = document.createRange();
    range.selectNodeContents(p);
    const sel = window.getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
    document.dispatchEvent(new Event("selectionchange"));
  });
  await page.waitForSelector("#selection-reply.visible", { timeout: 3000 });
  const pillBox = await page.locator("#selection-reply").boundingBox();
  assert(pillBox && pillBox.x >= 0 && pillBox.y >= 0 && pillBox.x + pillBox.width <= 980,
    `Selection Reply pill out of viewport: ${JSON.stringify(pillBox)}`);

  // Click floating Reply pill -> "> " lines in the composer with the caret under them, clears selection
  await page.click("#selection-reply");
  const quoteDraft = await page.evaluate(() => document.querySelector(".composer-input").textContent);
  assert(/^(@\S+\s+)?> .*Liquid Glass.*\n\u200b$/s.test(quoteDraft), `Expected the quote as "> " lines in the composer, got ${JSON.stringify(quoteDraft)}`);
  const composerFocused = await page.evaluate(() => document.activeElement === document.querySelector(".composer-input"));
  assert(composerFocused, "Composer should be focused after clicking Reply");
  const selectionCollapsed = await page.evaluate(() => window.getSelection().isCollapsed);
  assert(selectionCollapsed, "Selection should clear after clicking Reply");

  // Type under the quote and submit with Enter -> sent as typed, the reply right under the quote
  await page.keyboard.type("Looks crisp!");
  await page.keyboard.press("Enter");
  const quotedSends = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "send"));
  assert(quotedSends.length === 1 && quotedSends[0].mode === "steer", "Quoted reply sent via Enter steer");
  assert(quotedSends[0].text.startsWith("> ") && /[^\n]\nLooks crisp!$/.test(quotedSends[0].text),
    `Expected the quote then the reply on the next line, as typed, got: ${JSON.stringify(quotedSends[0].text)}`);
  assert(!quotedSends[0].text.includes("\u200b"), "no zero-width space is sent");

  // Render that sent quoted message via patch -> the bubble shows it as typed: "> " lines kept, styled, no quote box
  await page.evaluate((sentText) => {
    window.SwarmChat.receive({
      type: "patch",
      sessionId: "demo-chat-1",
      upsert: [{ id: "s-quoted-1", ord: 100, kind: "user", text: sentText }],
    });
  }, quotedSends[0].text);
  await page.waitForSelector(".block-user .md-src-quote", { timeout: 3000 });
  await page.waitForTimeout(100);
  const bubbleText = await page.locator(".block-user .user-text").last().textContent();
  assert(bubbleText.startsWith("> ") && bubbleText.includes("Liquid Glass") && /[^\n]\nLooks crisp!$/.test(bubbleText),
    `Expected the reply as typed in the bubble, got ${JSON.stringify(bubbleText)}`);

  // Right-click message bubble -> Liquid Glass context menu with Reply -> populates composer quote
  await page.locator(".block-user .user-text").last().click({ button: "right" });
  await page.waitForSelector("#msg-context-menu:not([hidden])", { timeout: 3000 });
  await page.click('#msg-context-menu [data-ctx-action="reply"]');
  assert((await page.evaluate(() => document.querySelector(".composer-input").textContent)) === "> Looks crisp!\n\u200b",
    "Context menu Reply quoted the clicked message");

  // 9. iOS Home (393px) and Mac Home: no model pill in the composer, no overflow
  await page.setViewportSize({ width: 393, height: 852 });
  await page.goto(`${baseUrl}/index.html?demo=home&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(150);
  assert(!(await page.locator(".model-pill").count()), "The composer holds no model pill");
  const iosHomeOverflow = await page.evaluate(() => document.documentElement.scrollWidth > window.innerWidth + 1);
  assert(!iosHomeOverflow, "iOS Home 393px must not overflow horizontally");
  // With an iPhone's safe areas (transparent nav bar on top, home indicator below) an empty Home is exactly one screen tall.
  await page.evaluate(() => { document.documentElement.style.setProperty("--safe-top", "116px"); document.documentElement.style.setProperty("--safe-bottom", "34px"); });
  await page.waitForTimeout(150);
  const homeFit = await page.evaluate(() => ({ sh: document.documentElement.scrollHeight, ih: window.innerHeight }));
  assert(homeFit.sh === homeFit.ih, `Empty iOS Home must not scroll: scrollHeight ${homeFit.sh} vs viewport ${homeFit.ih}`);
  await page.setViewportSize({ width: 980, height: 720 });
  await page.goto(`${baseUrl}/index.html?demo=home&platform=mac`, { waitUntil: "networkidle" });
  await page.waitForTimeout(150);

  // 10. On a Mac the model chip opens a floating menu, not the panel; native's pickModel still selects a model.
  await page.click(".composer-input");
  const modelChip = page.locator("[data-picker='model']");
  assert(await modelChip.isVisible() && (await modelChip.innerText()).includes("Neon"), "The panel shows the model chip");
  await modelChip.click();
  await page.waitForTimeout(350);
  assert(await page.locator("[data-slot='picker-pop']").isVisible() && !(await page.locator("[data-slot='picker']").isVisible()),
    "The model chip opens the floating menu on a Mac");
  await page.mouse.click(500, 100);
  await page.waitForTimeout(300);
  assert(!(await page.locator("[data-slot='picker-pop']").isVisible()), "A click outside closes the floating menu");
  await page.evaluate(() => { window.__swarmSent = []; });
  await page.evaluate(() => window.SwarmChat.receive({ type: "command", name: "pickModel", payload: "gemini-4-neon-xhigh" }));
  const picks = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "setModel").map((m) => m.model));
  assert(picks.join() === "gemini-4-neon-xhigh", `pickModel sends setModel (got ${picks})`);

  // 12. A transcript shorter than two screens loads earlier messages by itself; a long one waits for the button.
  await page.setViewportSize({ width: 393, height: 852 });
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(150);
  const fill = async (count, text) => page.evaluate(({ count, text }) => {
    window.__swarmSent = [];
    const items = [];
    for (let i = 0; i < count; i++) items.push({ id: `f${count}-${i}`, ord: i + 1, kind: i % 2 ? "agent" : "user", ts: 1763700000 + i, text });
    window.SwarmChat.receive({ type: "setSession", sessionId: `fill-${count}`, state: "idle", hasOlder: true, items });
    return { loads: window.__swarmSent.filter((m) => m.action === "loadOlder").length,
      button: !document.querySelector("[data-slot='earlier']").hidden };
  }, { count, text });
  const shortFill = await fill(3, "short");
  assert(shortFill.loads === 1 && !shortFill.button, `Short transcript loads older itself, no button: ${JSON.stringify(shortFill)}`);
  const longFill = await fill(40, "A paragraph long enough to wrap over several lines on an iPhone screen, so forty of them fill many screens.");
  assert(longFill.loads === 0 && longFill.button, `Long transcript keeps the button: ${JSON.stringify(longFill)}`);

  // 13. A member's @id links to that member; inline code stays literal, a member's name in it too.
  await page.evaluate(() => {
    window.__swarmSent = [];
    window.SwarmChat.receive({ type: "setSession", sessionId: "refs", state: "idle", hasOlder: false,
      members: [{ name: "train-eval", conversation: "conv-train", state: "idle" }],
      items: [{ id: "r1", ord: 1, kind: "agent", ts: 1763700000, text: "Ask @train-eval (`train-eval`) about `foo.py`." }] });
  });
  await page.waitForTimeout(100);
  const refs = await page.evaluate(() => ({
    links: [...document.querySelectorAll(".agent-body .member-ref .member-ref-name")].map((e) => e.textContent),
    codes: [...document.querySelectorAll(".agent-body code")].map((e) => e.textContent),
    idleSpins: document.querySelectorAll(".agent-body .member-ref .spinner").length,
  }));
  assert(refs.links.join() === "train-eval" && refs.codes.join() === "train-eval,foo.py" && refs.idleSpins === 0, `Member refs: ${JSON.stringify(refs)}`);
  await page.click(".agent-body .member-ref");
  const opened = await page.evaluate(() => window.__swarmSent.filter((m) => m.action === "openMember").map((m) => m.sessionId));
  assert(opened.join() === "conv-train", `Tapping a member ref opens it: ${opened}`);

  // 13b. [name](conversation://<id>) (agy's worker link) shows as that member and opens it.
  await page.evaluate(() => {
    window.__swarmSent = [];
    window.SwarmChat.receive({ type: "setSession", sessionId: "conv-links", state: "idle", hasOlder: false,
      members: [{ name: "sandbox-quota-guard", conversation: "e0f189e9-8cc2-4508-8b28-0ac612a406a5", state: "idle", icon: "shield" }],
      items: [{ id: "c1", ord: 1, kind: "agent", ts: 1763700000,
        text: "Started [sandbox-quota-guard](conversation://e0f189e9-8cc2-4508-8b28-0ac612a406a5) and [old](conversation://abc-123). See [docs](https://example.com)." }] });
  });
  await page.waitForTimeout(100);
  const convRefs = await page.evaluate(() => ({
    names: [...document.querySelectorAll(".agent-body .member-ref .member-ref-name")].map((e) => e.textContent),
    icons: document.querySelectorAll(".agent-body .member-ref .member-ref-icon").length,
    raw: document.querySelector(".agent-body").textContent.includes("conversation://"),
    links: [...document.querySelectorAll(".agent-body a[href]")].map((a) => a.getAttribute("href")),
    callout: getComputedStyle(document.querySelector(".agent-body a[href]")).webkitTouchCallout || "default",
  }));
  assert(convRefs.names.join() === "sandbox-quota-guard,old" && convRefs.icons === 2 && !convRefs.raw
    && convRefs.links.join() === "https://example.com" && convRefs.callout !== "none", `Conversation links: ${JSON.stringify(convRefs)}`);
  // Copying text across agent chips gives each agent's name as plain text.
  const chipCopy = await page.evaluate(() => {
    const r = document.createRange();
    r.selectNodeContents(document.querySelector(".agent-body p"));
    const s = getSelection(); s.removeAllRanges(); s.addRange(r);
    const dt = new DataTransfer();
    document.dispatchEvent(new ClipboardEvent("copy", { clipboardData: dt, bubbles: true, cancelable: true }));
    s.removeAllRanges();
    return dt.getData("text/plain");
  });
  assert(chipCopy === "Started sandbox-quota-guard and old. See docs.", `Copy across agent chips: ${JSON.stringify(chipCopy)}`);
  await page.click(".agent-body .member-ref");
  const convOpened = await page.evaluate(() => window.__swarmSent.filter((m) => m.action === "openMember").map((m) => m.sessionId));
  assert(convOpened.join() === "e0f189e9-8cc2-4508-8b28-0ac612a406a5", `Tapping a conversation link opens it: ${convOpened}`);

  // 13c. An answer 5+ minutes after the message before it gets a left-aligned bare time line (not
  // a centered separator); a quick one gets none.
  const agentSeps = await page.evaluate(() => {
    const t0 = Math.floor(Date.now() / 1000) - 3600;
    window.SwarmChat.receive({ type: "setSession", sessionId: "agent-gap", state: "idle", hasOlder: false,
      items: [
        { id: "g0", ord: 1, kind: "user", ts: t0, text: "go" },
        { id: "g1", ord: 2, kind: "agent", ts: t0 + 60, text: "First answer." },
        { id: "g2", ord: 3, kind: "tool", ts: t0 + 120, tool: { name: "read_file", verb: "Read", icon: "description", summary: "a.txt", status: "done" } },
        { id: "g3", ord: 4, kind: "agent", ts: t0 + 300, text: "Quick follow-up." },
        { id: "g4", ord: 5, kind: "agent", ts: t0 + 300 + 11 * 60, text: "Much later." },
      ] });
    return {
      left: [...document.querySelectorAll("[data-block-id]")].filter((el) => el.querySelector(".turn-source.turn-time"))
        .map((el) => (el.querySelector(".agent-body") || {}).textContent || "user"),
      centered: [...document.querySelectorAll(".time-sep")].map((el) => el.textContent),
    };
  });
  assert(agentSeps.left.join() === "Much later.", `Left time line only over the late answer: ${JSON.stringify(agentSeps)}`);
  assert(agentSeps.centered.every((c) => !/\d\d:\d\d/.test(c)), `Centered separators hold days only: ${JSON.stringify(agentSeps)}`);

  // 14. A thought followed by a step stays above it; the thought going on now shows.
  const thoughtRows = async (items) => page.evaluate((items) => {
    window.SwarmChat.receive({ type: "setSession", sessionId: `think-${items.length}`, state: "working", working: true, hasOlder: false, items });
    const text = (document.querySelector(".live-area .live-pane:not(.live-pane-out)") || {}).textContent || "";
    return text.includes("Mid-run") + "/" + text.includes("right now");
  }, items);
  const tool = (id, ord) => ({ id, ord, kind: "tool", ts: 1763700000 + ord, tool: { name: "read_file", verb: "Read", icon: "description", summary: "a.txt", status: "done" } });
  const base = [{ id: "u", ord: 1, kind: "user", ts: 1763700000, text: "go" }, tool("t1", 2),
    { id: "th1", ord: 3, kind: "thought", ts: 1763700003, text: "Mid-run thought" }, tool("t2", 4)];
  const midOnly = await thoughtRows(base);
  assert(midOnly === "true/false", `A thought stays above the step that follows it (got ${midOnly})`);
  const withNow = await thoughtRows(base.concat([{ id: "th2", ord: 5, kind: "thought", ts: 1763700005, text: "Thinking right now" }]));
  assert(withNow.endsWith("/true"), `The current thought shows (got ${withNow})`);

  // 11. A wide Markdown table stays a table: it fits the Mac's reading column; on an iPhone it
  // scrolls smoothly sideways inside its own box without collapsing any column, and the page
  // itself never scrolls sideways.
  const wideTable = "| 模型 | 总步数 | 重复遍数 | 强退率 | 单步风险 | 同题配对 | 备注 |\n|---|---:|---:|---:|---:|---|---|\n| 永竞 2ep（`417477`） | 641 | **2.0 遍** | **9.1%** (3/33) | 0.46 | `+0.032`（反超） | 这是一段很长的没有空格的中文备注说明文字用来验证窄屏下不会变成几百像素不换行的单行长条 |\n";
  for (const [platform, width, scrolls] of [["ios", 393, true], ["mac", 980, false]]) {
    await page.setViewportSize({ width, height: 852 });
    await page.goto(`${baseUrl}/index.html?demo=chat&platform=${platform}`, { waitUntil: "networkidle" });
    await page.waitForTimeout(150);
    await page.evaluate((text) => SwarmChat.receive({ type: "patch", sessionId: SwarmChat.getState().sessionId,
      upsert: [{ id: "wide-table", ord: 99999999, kind: "agent", ts: 1763709999, text }] }), wideTable);
    await page.waitForTimeout(150);
    const t = await page.evaluate(() => {
      const wrap = [...document.querySelectorAll(".md-table-wrap")].pop();
      wrap.scrollIntoView();
      const ths = [...wrap.querySelectorAll("th")];
      const tds = [...wrap.querySelectorAll("tbody tr:first-child td")];
      const first = tds[0];
      const last = tds[tds.length - 1];
      const maxScroll = Math.max(0, wrap.scrollWidth - wrap.clientWidth);
      wrap.scrollLeft = maxScroll;
      const scrolledRight = last.getBoundingClientRect().right <= wrap.getBoundingClientRect().right + 2;
      wrap.scrollLeft = 0;
      return { overflow: wrap.scrollWidth - wrap.clientWidth, page: document.documentElement.scrollWidth - window.innerWidth,
        header: getComputedStyle(wrap.querySelector("thead")).display, headLines: ths.map((th) => Math.round(th.getBoundingClientRect().height)),
        firstW: Math.round(first.getBoundingClientRect().width), lastCellW: Math.round(last.getBoundingClientRect().width),
        minColW: Math.min(...tds.map((td) => Math.round(td.getBoundingClientRect().width))), scrolledRight };
    });
    assert(t.header === "table-header-group", `${platform} ${width}px: table keeps its header row`);
    assert(t.page <= 0, `${platform} ${width}px: page scrolls sideways by ${t.page}px`);
    assert(new Set(t.headLines).size === 1, `${platform} ${width}px: header cells keep one line (${t.headLines})`);
    assert(t.minColW >= 55 && t.firstW >= 95, `${platform} ${width}px: no column collapses (${JSON.stringify(t)})`);
    if (scrolls) {
      assert(t.overflow > 0 && t.scrolledRight, `${platform} ${width}px: table scrolls cleanly to reveal last column ${JSON.stringify(t)}`);
      assert(t.lastCellW <= 265, `${platform} ${width}px: Chinese cell wraps instead of stretching (${t.lastCellW}px)`);
    } else assert(t.overflow <= 0, `${platform} ${width}px: table scrolls sideways by ${t.overflow}px`);
  }

  // 15. Link safety (no swarm:/data:/blob:/relative / links) & single-escaped & query strings
  await page.setViewportSize({ width: 393, height: 852 });
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(120);
  const linkCheck = await page.evaluate(() => {
    const md = [
      "Safe: [Query](https://example.com/path?a=1&b=2&c=3) and https://example.com/bare?x=1&y=2.",
      "Blocked: [Rel](/README.md) [Swarm](swarm://app/index.html) [Data](data:text/html,hi) [Blob](blob:https://x/1) [JS](javascript:alert(1))",
      "Img: ![ok](https://example.com/i.png?w=10&h=20)",
      "- [x] https://example.com/super/long/unbroken/task/item/url/that/must/wrap/cleanly/without/horizontal/overflow/at/393px",
    ].join("\n\n");
    window.SwarmChat.receive({
      type: "setSession",
      sessionId: "link-safety",
      state: "idle",
      items: [
        { id: "m1", ord: 1, kind: "agent", text: md },
        { id: "f1", ord: 2, kind: "error", text: "Error: https://example.com/very/long/unbroken/error/detail/without/any/spaces/at/all/1234567890" },
        { id: "t3", ord: 3, kind: "agent", text: "| File | Status | Note |\n|---|---|---|\n| /Users/developer/Projects/agentix/apps/swarm/ios/Swarm/ChatWebHost.swift | Updated | Fixed WebView bridge lifecycle and safe-area clamping |" },
      ],
    });
    const links = [...document.querySelectorAll(".agent-body a")].map((a) => ({
      href: a.getAttribute("href"),
      text: a.textContent,
    }));
    const img = document.querySelector(".agent-body img");
    const bodyText = document.querySelector(".agent-body").textContent;
    const tWrap = document.querySelector(".md-table-wrap");
    const firstTd = tWrap.querySelector("td");
    return {
      links,
      imgSrc: img ? img.getAttribute("src") : null,
      bodyText,
      pageOverflow: document.documentElement.scrollWidth - window.innerWidth,
      col1Width: Math.round(firstTd.getBoundingClientRect().width),
      col1CellOverflow: Math.max(0, firstTd.scrollWidth - firstTd.clientWidth),
    };
  });
  assert(linkCheck.links.length === 3, `Only https links become <a> (got ${JSON.stringify(linkCheck.links)})`);
  assert(linkCheck.links[0].href === "https://example.com/path?a=1&b=2&c=3", `Markdown link & uncorrupted: ${linkCheck.links[0].href}`);
  assert(linkCheck.links[1].href === "https://example.com/bare?x=1&y=2", `Bare link & uncorrupted: ${linkCheck.links[1].href}`);
  assert(linkCheck.imgSrc === "https://example.com/i.png?w=10&h=20", `Img src & uncorrupted: ${linkCheck.imgSrc}`);
  assert(linkCheck.bodyText.includes("Rel") && linkCheck.bodyText.includes("Swarm") && linkCheck.bodyText.includes("Data") && linkCheck.bodyText.includes("Blob"),
    "Blocked links keep readable label text");
  assert(linkCheck.pageOverflow <= 0, `Long task/error URLs must not overflow 393px (got ${linkCheck.pageOverflow}px)`);
  assert(linkCheck.col1Width >= 120 && linkCheck.col1Width <= 265 && linkCheck.col1CellOverflow <= 1,
    `3-col table long path wraps cleanly inside capped cell (got width=${linkCheck.col1Width}px, overflow=${linkCheck.col1CellOverflow}px)`);

  // 17. Document-level layered Esc (even when focus is on a button), IME Escape guard, dragDepth reset
  await page.setViewportSize({ width: 980, height: 720 });
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=mac`, { waitUntil: "networkidle" });
  await page.waitForTimeout(150);
  await page.evaluate(() => {
    window.__swarmSent = [];
    window.SwarmChat.receive({
      type: "patch",
      sessionId: "demo-chat-1",
      working: true,
      target: { id: "w1", name: "worker-1" },
    });
    window.SwarmChat.receive({ type: "command", name: "replySelection", payload: "quoted line" });
  });
  // Open the plus menu (focus is now on button, NOT composer-input)
  await page.click('[data-menu-toggle="plus"]');
  // Also create a selection + open context menu
  await page.locator(".block-user .user-text").first().click({ button: "right" });
  await page.waitForSelector("#msg-context-menu:not([hidden])");

  // Esc 1: closes msgContextMenu
  await page.keyboard.press("Escape");
  assert(await page.locator("#msg-context-menu").isHidden(), "Esc 1 closes msgContextMenu");
  assert(await page.locator('.pop-menu[data-menu="plus"]').isVisible(), "Esc 1 leaves the plus menu open");
  // Esc 2: closes openMenu
  await page.keyboard.press("Escape");
  assert(await page.locator('.pop-menu[data-menu="plus"]').isHidden(), "Esc 2 closes the plus menu");
  // IME 80ms guard blocks Escape from stopping working agent right after compositionend
  await page.evaluate(() => {
    const inp = document.querySelector(".composer-input");
    inp.focus();
    inp.dispatchEvent(new CompositionEvent("compositionstart", { bubbles: true }));
    inp.dispatchEvent(new CompositionEvent("compositionend", { bubbles: true }));
  });
  await page.keyboard.press("Escape");
  assert((await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "stop").length)) === 0, "IME 80ms guard must block Escape stop");
  await page.waitForTimeout(100);
  // Esc 5 (after 80ms): stops working agent
  await page.keyboard.press("Escape");
  assert((await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "stop").length)) === 1, "Esc 5 stops working agent");

  // dragDepth reset on dragleave(relatedTarget==null) and window.blur
  const dragReset = await page.evaluate(() => {
    const dt = new DataTransfer();
    dt.items.add(new File(["x"], "a.txt", { type: "text/plain" }));
    window.dispatchEvent(new DragEvent("dragenter", { dataTransfer: dt }));
    window.dispatchEvent(new DragEvent("dragenter", { dataTransfer: dt }));
    const shown = !document.getElementById("drop-ring").hidden;
    window.dispatchEvent(new DragEvent("dragleave", { relatedTarget: null }));
    const hiddenAfterLeave = document.getElementById("drop-ring").hidden;
    window.dispatchEvent(new DragEvent("dragenter", { dataTransfer: dt }));
    window.dispatchEvent(new Event("blur"));
    const hiddenAfterBlur = document.getElementById("drop-ring").hidden;
    return { shown, hiddenAfterLeave, hiddenAfterBlur };
  });
  assert(dragReset.shown && dragReset.hiddenAfterLeave && dragReset.hiddenAfterBlur, `dragDepth reset failed: ${JSON.stringify(dragReset)}`);

  // 18. Right-click message B while message A is selected targets B + Copy Code on code blocks + safe-top clamping
  await page.evaluate(() => {
    window.__swarmSent = [];
    document.documentElement.style.setProperty("--safe-top", "88px");
    window.SwarmChat.receive({
      type: "setSession",
      sessionId: "ctx-test",
      state: "idle",
      items: [
        { id: "uA", ord: 1, kind: "user", text: "Message Alpha" },
        { id: "uB", ord: 2, kind: "user", text: "Message Beta" },
        { id: "aC", ord: 3, kind: "agent", text: "Snippet:\n\n```js\nconst answer = 42;\n```" },
      ],
    });
  });
  await page.waitForTimeout(100);
  // Select text in Message Alpha
  await page.evaluate(() => {
    const a = document.querySelectorAll(".block-user .user-text")[0];
    const range = document.createRange();
    range.selectNodeContents(a);
    const sel = window.getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
    document.dispatchEvent(new Event("selectionchange"));
  });
  // Right-click Message Beta -> clears Alpha selection, quotes Beta
  await page.locator(".block-user .user-text").nth(1).click({ button: "right" });
  await page.waitForSelector("#msg-context-menu:not([hidden])");
  await page.click('#msg-context-menu [data-ctx-action="reply"]');
  assert((await page.evaluate(() => document.querySelector(".composer-input").textContent)).endsWith("> Message Beta\n\u200b"), "Right-click B while A selected must target B");
  // Right-click code block -> Copy Code copies only the code
  await page.locator(".md-code pre").first().click({ button: "right" });
  await page.waitForSelector('#msg-context-menu [data-ctx-action="copy-code"]');
  await page.click('#msg-context-menu [data-ctx-action="copy-code"]');
  const copiedCode = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "copyText").pop()?.text);
  assert(copiedCode && copiedCode.trim() === "const answer = 42;", `Copy Code copied wrong text: ${JSON.stringify(copiedCode)}`);
  // Safe-top clamping for context menu & drop-ring
  const safeTopCheck = await page.evaluate(() => {
    const u = document.querySelector(".block-user .user-text");
    u.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 20, clientY: 10 }));
    const ctxTop = document.getElementById("msg-context-menu").getBoundingClientRect().top;
    const ring = document.getElementById("drop-ring");
    ring.hidden = false;
    const ringTop = ring.getBoundingClientRect().top;
    ring.hidden = true;
    return { ctxTop, ringTop };
  });
  assert(safeTopCheck.ctxTop >= 96 && safeTopCheck.ringTop >= 94, `Safe-top violated: ${JSON.stringify(safeTopCheck)}`);

  // 19. Consecutive Ctrl-K appends killBuffer; Home clears itemsOrder + restores/syncs draft; isEditingText resets; Couldn't load Retry
  await page.evaluate(() => {
    window.__swarmSent = [];
    const inp = document.querySelector(".composer-input");
    inp.focus();
    inp.textContent = "one\ntwo\nthree";
    const range = document.createRange();
    range.setStart(inp.firstChild, 0);
    range.collapse(true);
    const sel = window.getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
  });
  await page.keyboard.press("Control+k");
  await page.keyboard.press("Control+k");
  await page.keyboard.press("Control+k");
  await page.keyboard.press("Control+y");
  const afterKillYank = await page.evaluate(() => document.querySelector(".composer-input").innerText);
  assert(afterKillYank === "one\ntwo\nthree", `Consecutive Ctrl-K must append killBuffer (got ${JSON.stringify(afterKillYank)})`);

  // Switch to Home with msg.draft -> resets editingState, clears itemsOrder (ArrowUp won't recall chat), syncs Home draft
  await page.evaluate(() => {
    window.__swarmSent = [];
    window.SwarmChat.receive({ type: "setHome", mode: "chat", folders: [], models: [], draft: "saved home draft" });
  });
  const homeDraftState = await page.evaluate(() => ({
    text: document.querySelector(".composer-input").textContent,
    resetEdit: (window.__swarmSent || []).some((m) => m.action === "editingState" && m.editing === false),
  }));
  assert(homeDraftState.text === "saved home draft", `Home must restore msg.draft (got ${JSON.stringify(homeDraftState.text)})`);
  assert(homeDraftState.resetEdit, "setHome must reset editingState=false");
  await page.evaluate(() => {
    window.__swarmSent = [];
    const inp = document.querySelector(".composer-input");
    inp.textContent = "";
    inp.focus();
  });
  await page.keyboard.press("ArrowUp");
  assert((await page.evaluate(() => document.querySelector(".composer-input").textContent)) === "", "Home ArrowUp must not recall previous chat message");
  await page.keyboard.type("new home note");
  await page.waitForFunction(
    () => (window.__swarmSent || []).some((m) => m.action === "draftChanged" && m.sessionId === "" && m.text === "new home note"),
    null,
    { timeout: 2000 }
  );

  // Couldn't load empty state Retry button posts {action: "retryLoad"}
  await page.evaluate(() => {
    window.__swarmSent = [];
    window.SwarmChat.receive({ type: "setSession", sessionId: "err-1", error: "Connection timed out", items: [] });
  });
  await page.waitForSelector("[data-retry-load]");
  await page.click("[data-retry-load]");
  const retryLoads = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "retryLoad"));
  assert(retryLoads.length === 1, "Retry button must post {action: 'retryLoad'}");

  // 21. Native iOS selection pill suppression + perf.js visibilitychange filtering
  const nativePage = await browser.newPage({ viewport: { width: 393, height: 852 }, colorScheme: "light" });
  await nativePage.addInitScript(() => {
    window.__nativeSent = [];
    window.webkit = { messageHandlers: { swarm: { postMessage(m) { window.__nativeSent.push(m); } } } };
  });
  await nativePage.goto(`${baseUrl}/index.html?demo=none&platform=ios`, { waitUntil: "networkidle" });
  await nativePage.evaluate(() => {
    window.SwarmChat.receive({ type: "init", platform: "ios" });
    window.SwarmChat.receive({
      type: "setSession",
      sessionId: "ios-native",
      state: "idle",
      // The agent's text is not selectable on a touch screen (a long press opens its menu); yours is.
      items: [{ id: "u1", ord: 1, kind: "user", text: "Native iOS selection test text." }],
    });
    const p = document.querySelector(".user-text");
    const range = document.createRange();
    range.selectNodeContents(p);
    const sel = window.getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
    document.dispatchEvent(new Event("selectionchange"));
  });
  await nativePage.waitForTimeout(100);
  const nativeSel = await nativePage.evaluate(() => ({
    pillHidden: document.getElementById("selection-reply").hidden,
    notifiedSwift: window.__nativeSent.some((m) => m.action === "selectionState" && m.canReply === true),
  }));
  assert(nativeSel.pillHidden && nativeSel.notifiedSwift, `Native iOS must hide web selection pill while notifying Swift: ${JSON.stringify(nativeSel)}`);

  // Keyboard visualViewport shrink drops 34px --safe-bottom redundancy. These are the rules of the
  // regular dock (iPad and the Mac); the page is phone-wide, so it says
  // phone: false. The iPhone panel (insets from the screen's corners, its own transition) is `panel`.
  await nativePage.evaluate(() => {
    window.SwarmChat.receive({ type: "init", platform: "ios", phone: false });
    document.documentElement.style.setProperty("--safe-bottom", "34px");
    window.SwarmChat.receive({
      type: "setSession",
      sessionId: "ios-kb",
      state: "idle",
      model: "gemini-4-neon-high",
      models: [
        { id: "gemini-4-neon-high", name: "Gemini 4 Neon (High)" },
        { id: "gemini-4-neon-low", name: "Gemini 4 Neon (Low)" },
        { id: "claude-opus-5-5-high", name: "Claude Opus 5.5 (High)" },
      ],
      items: [{ id: "u1", ord: 1, kind: "user", text: "hi" }],
    });
  });
  // A shorter viewport with nothing focused is a layout change (the pane under its tab row), not a keyboard.
  const fullSize = nativePage.viewportSize();
  await nativePage.setViewportSize({ width: fullSize.width, height: fullSize.height - 160 });
  await nativePage.waitForTimeout(150);
  assert(!(await nativePage.evaluate(() => document.documentElement.classList.contains("keyboard-open"))),
    "A shorter viewport without a focused input must not count as a keyboard");
  await nativePage.setViewportSize(fullSize);
  await nativePage.waitForTimeout(150);
  await nativePage.click(".composer-input");
  await nativePage.setViewportSize({ width: 393, height: 480 });
  await nativePage.waitForFunction(() => document.documentElement.classList.contains("keyboard-open"), { timeout: 1500 }).catch(() => {});
  await nativePage.waitForTimeout(50);
  const kbCheck = await nativePage.evaluate(() => {
    const kbOpen = document.documentElement.classList.contains("keyboard-open");
    const dockPadBottom = parseFloat(getComputedStyle(document.getElementById("composer-dock")).paddingBottom);
    return { kbOpen, dockPadBottom };
  });
  assert(kbCheck.kbOpen && kbCheck.dockPadBottom <= 10, `Keyboard open must drop 34px home indicator padding: ${JSON.stringify(kbCheck)}`);

  // 22. Native iOS keyboard dismiss must always zero --kb-offset and restore safe-area dock/mask
  // even when WKWebView visualViewport lags behind (e.g. 134px stale kbGap after interactive/IME dismiss)
  await nativePage.setViewportSize(fullSize);
  await nativePage.waitForTimeout(80);
  const nativeKbDismiss = await nativePage.evaluate(async () => {
    const waitFrame = () => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));
    document.documentElement.style.setProperty("--safe-bottom", "34px");

    // Simulate a lagging WKWebView visualViewport whose height trails innerHeight by 134px.
    const fakeVvListeners = new Map();
    const fakeVv = {
      width: window.innerWidth,
      height: window.innerHeight - 134,
      offsetTop: 0,
      addEventListener(type, fn) {
        if (!fakeVvListeners.has(type)) fakeVvListeners.set(type, new Set());
        fakeVvListeners.get(type).add(fn);
      },
      dispatch(type) {
        for (const fn of (fakeVvListeners.get(type) || [])) fn();
      },
    };
    const origVvDesc = Object.getOwnPropertyDescriptor(window, "visualViewport");
    Object.defineProperty(window, "visualViewport", { configurable: true, get: () => fakeVv });

    try {
      // Native init with keyboard closed: lagging vv must not lift composer.
      window.SwarmChat.receive({ type: "init", platform: "ios", phone: false, keyboardOpen: false, keyboardOffset: 0 });
      window.dispatchEvent(new Event("resize"));
      await waitFrame();
      const afterInit = {
        kbOpen: document.documentElement.classList.contains("keyboard-open"),
        kbOffset: getComputedStyle(document.documentElement).getPropertyValue("--kb-offset").trim(),
        dockPad: parseFloat(getComputedStyle(document.getElementById("composer-dock")).paddingBottom),
      };

      // Native keyboard opens -> keyboard-open drops 34px safe-bottom to 8px, offset stays 0.
      window.SwarmChat.receive({ type: "viewport", busyMs: 400, keyboardOpen: true, keyboardOffset: 0 });
      await waitFrame();
      const whileOpen = {
        kbOpen: document.documentElement.classList.contains("keyboard-open"),
        kbOffset: getComputedStyle(document.documentElement).getPropertyValue("--kb-offset").trim(),
        dockPad: parseFloat(getComputedStyle(document.getElementById("composer-dock")).paddingBottom),
      };

      // Native keyboard hides (interactive/IME dismiss) while vv.height still lags 134px behind innerHeight.
      window.SwarmChat.receive({ type: "viewport", busyMs: 400, keyboardOpen: false, keyboardOffset: 0 });
      window.dispatchEvent(new Event("resize"));
      window.SwarmChat.receive({ type: "viewport", busyMs: 0, keyboardOpen: false, keyboardOffset: 0, settled: true });
      await waitFrame();

      const dock = document.getElementById("composer-dock");
      const box = document.querySelector(".composer-box");
      const mask = document.getElementById("composer-mask");
      const boxRect = box.getBoundingClientRect();
      const maskRect = mask.getBoundingClientRect();
      const afterDismiss = {
        kbOpen: document.documentElement.classList.contains("keyboard-open"),
        kbOffset: getComputedStyle(document.documentElement).getPropertyValue("--kb-offset").trim(),
        vvHeight: getComputedStyle(document.documentElement).getPropertyValue("--vv-height").trim(),
        innerHeight: window.innerHeight,
        dockPad: parseFloat(getComputedStyle(dock).paddingBottom),
        gapBelowBox: Math.round(window.innerHeight - boxRect.bottom),
        maskBottomGap: Math.round(window.innerHeight - maskRect.bottom),
        maskTopDiff: Math.abs(maskRect.top - (boxRect.top + boxRect.height / 2)),
        dockVarDiff: Math.abs(parseFloat(getComputedStyle(document.documentElement).getPropertyValue("--dock-height")) - dock.getBoundingClientRect().height),
      };

      // iPad safe-bottom (20px) preserved after keyboard dismiss.
      document.documentElement.style.setProperty("--safe-bottom", "20px");
      window.SwarmChat.receive({ type: "viewport", busyMs: 0, keyboardOpen: false, keyboardOffset: 0, settled: true });
      await waitFrame();
      const ipadDismiss = {
        kbOpen: document.documentElement.classList.contains("keyboard-open"),
        dockPad: parseFloat(getComputedStyle(dock).paddingBottom),
        gapBelowBox: Math.round(window.innerHeight - box.getBoundingClientRect().bottom),
      };

      return { afterInit, whileOpen, afterDismiss, ipadDismiss };
    } finally {
      if (origVvDesc) Object.defineProperty(window, "visualViewport", origVvDesc);
      else delete window.visualViewport;
    }
  });
  assert(!nativeKbDismiss.afterInit.kbOpen && nativeKbDismiss.afterInit.kbOffset === "0px" && nativeKbDismiss.afterInit.dockPad === 34,
    `Native init with lagging vv must keep composer at safe-bottom: ${JSON.stringify(nativeKbDismiss.afterInit)}`);
  assert(nativeKbDismiss.whileOpen.kbOpen && nativeKbDismiss.whileOpen.kbOffset === "0px" && nativeKbDismiss.whileOpen.dockPad <= 10,
    `Native keyboard open must drop safe-bottom without double kb-offset: ${JSON.stringify(nativeKbDismiss.whileOpen)}`);
  assert(!nativeKbDismiss.afterDismiss.kbOpen
    && nativeKbDismiss.afterDismiss.kbOffset === "0px"
    && nativeKbDismiss.afterDismiss.vvHeight === `${nativeKbDismiss.afterDismiss.innerHeight}px`
    && nativeKbDismiss.afterDismiss.dockPad === 34
    && Math.abs(nativeKbDismiss.afterDismiss.gapBelowBox - 34) <= 1
    && Math.abs(nativeKbDismiss.afterDismiss.maskBottomGap) <= 1
    && nativeKbDismiss.afterDismiss.maskTopDiff <= 1
    && nativeKbDismiss.afterDismiss.dockVarDiff <= 1,
    `Native keyboard dismiss must return composer & mask to bottom safe area even with stale vv gap: ${JSON.stringify(nativeKbDismiss.afterDismiss)}`);
  assert(!nativeKbDismiss.ipadDismiss.kbOpen && nativeKbDismiss.ipadDismiss.dockPad === 20 && Math.abs(nativeKbDismiss.ipadDismiss.gapBelowBox - 20) <= 1,
    `iPad bottom safe area must be preserved after keyboard dismiss: ${JSON.stringify(nativeKbDismiss.ipadDismiss)}`);

  // perf.js filters timings across visibilitychange
  const perfVis = await nativePage.evaluate(async () => {
    window.__nativeSent = [];
    window.SwarmChat.receive({ type: "patch", sessionId: "ios-kb", upsert: [{ id: "p2", ord: 2, kind: "agent", text: "test" }] });
    document.dispatchEvent(new Event("visibilitychange"));
    await new Promise((r) => setTimeout(r, 120));
    const telemetry = window.__nativeSent.filter((m) => m.action === "telemetry").flatMap((m) => m.events || []);
    return telemetry.filter((e) => e.kind === "render").length;
  });
  assert(perfVis === 0, `perf.js must drop render timings across visibilitychange (got ${perfVis})`);
  await nativePage.close();

  await page.close();
  assert(errors.length === 0, `Interaction test errors:\n${errors.join("\n")}`);
  console.log("interaction tests: ALL PASSED");
}

// Streaming: text released at a steady pace that only ever grows, the page following the bottom
// without jumps or overshoot, few fading spans, and the final DOM equal to a plain render.
async function runStreamingTest(browser, baseUrl, c) {
  const page = await browser.newPage({ viewport: { width: c.width, height: c.height }, colorScheme: "light" });
  const errors = [];
  page.on("pageerror", (e) => errors.push(`pageerror: ${e.message}`));
  page.on("console", (m) => { if (m.type() === "error") errors.push(`console.error: ${m.text()}`); });
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=${c.platform}`, { waitUntil: "networkidle" });
  await page.waitForTimeout(300);
  await page.evaluate(() => window.scrollTo(0, document.documentElement.scrollHeight));
  await page.waitForTimeout(200);

  const TEXT = "看了一下推送链路，文字一块一块跳出来是两层节流叠在一起：\n\n## 原因\n\n- 服务端 **每 125ms** 推一次\n- 整条消息重新渲染 `innerHTML`\n- 停在底部时瞬间跳到底\n\n| 文件 | 改动 |\n|---|---|\n| app.js | 只重画最后一块 |\n| app.css | 新字淡入 |\n\n```js\nconst rate = Math.max(35, backlog / 0.28);\n```\n\n**已经写完的段落**不会再被替换。Ship it 🚀 next build?";
  const result = await page.evaluate(async (TEXT) => {
    const samples = [];
    let sampling = true;
    // Each frame as it is painted: a ResizeObserver runs after every animation-frame callback (the
    // app's scroll follower among them), so a nudged probe reads the frame's final layout.
    const probe = document.body.appendChild(document.createElement("div"));
    probe.style.cssText = "position:fixed;left:0;top:0;height:1px;width:1px;pointer-events:none";
    new ResizeObserver(() => {
      const max = document.documentElement.scrollHeight - window.innerHeight;
      const el = document.querySelector('[data-block-id="live900"] .agent-body, [data-block-id="s900"] .agent-body');
      // Where the conversation ends on screen: the follower keeps it put while text grows above it.
      const last = [...document.querySelectorAll("[data-slot='blocks'] > [data-block-id]:not(.leaving)")].pop();
      samples.push({ y: window.scrollY, max, len: el ? el.textContent.length : 0, spans: document.querySelectorAll(".text-in").length,
        end: last ? last.getBoundingClientRect().bottom : 0 });
    }).observe(probe);
    const tick = () => {
      probe.style.width = probe.style.width === "1px" ? "2px" : "1px";
      if (sampling) requestAnimationFrame(tick);
    };
    requestAnimationFrame(tick);
    const send = (m) => window.SwarmChat.receive(Object.assign({ type: "patch", sessionId: "demo-chat-1" }, m));
    const wait = (ms) => new Promise((r) => setTimeout(r, ms));
    send({ state: "working", upsert: [{ id: "u899", ord: 899, kind: "user", text: "流式输出能不能更丝滑？" }] });
    await wait(300);
    let n = 0;
    while (n < TEXT.length) {
      n = Math.min(TEXT.length, n + 6 + Math.floor(Math.random() * 10));
      send({ upsert: [{ id: "live900", ord: 900, kind: "agent", live: true, text: TEXT.slice(0, n) }] });
      await wait(125);
    }
    const liveEl = document.querySelector('[data-block-id="live900"]');
    // The saved answer differs from the streamed one in whitespace and its last characters.
    send({ state: "idle", remove: ["live900"], upsert: [{ id: "s900", ord: 900, kind: "agent", text: TEXT + "\n" }] });
    await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));
    // The turn's work card (block "live") gives way as the turn ends (build 265); the answer itself
    // and every other block stay put.
    const kept = document.querySelector('[data-block-id="s900"]') === liveEl
      && [...document.querySelectorAll(".leaving")].every((e) => e.dataset.blockId === "live");
    window.__leav = [...document.querySelectorAll(".leaving")].map((e) => e.dataset.blockId + "/" + e.className).join();
    await wait(1500);
    sampling = false;
    const el = document.querySelector('[data-block-id="s900"] .agent-body');
    const tmp = document.createElement("div");
    tmp.innerHTML = window.SwarmMarkdown.render(TEXT);
    const norm = (s) => s.replace(/\s+/g, " ").trim();
    return {
      samples,
      same: el ? norm(el.textContent) === norm(tmp.textContent) : false,
      kept, leav: window.__leav,
      html: el ? el.innerHTML.length : 0,
      bottomGap: document.documentElement.scrollHeight - window.innerHeight - window.scrollY,
    };
  }, TEXT);

  let shrink = 0, maxStep = 0, past = 0, maxSpans = 0, back = 0;
  for (let i = 1; i < result.samples.length; i += 1) {
    const a = result.samples[i - 1], b = result.samples[i];
    if (b.len && b.len < a.len) shrink += 1;
    // What the text grew in a frame is scrolled at once (build 271), so the scroll position may
    // step by a block's height; the end of the conversation must not move on screen while the
    // answer streams.
    if (a.len && b.len && a.end && b.end) maxStep = Math.max(maxStep, Math.abs(b.end - a.end));
    if (b.y < a.y - 0.5) back = Math.max(back, a.y - b.y);
    if (b.y > b.max + 1) past += 1;
    maxSpans = Math.max(maxSpans, b.spans);
  }
  console.log(`streaming ${c.name}: frames=${result.samples.length} maxEndStep=${maxStep.toFixed(1)}px back=${back.toFixed(1)}px maxSpans=${maxSpans} bottomGap=${result.bottomGap}`);
  assert(result.same, `${c.name}: streamed text must end equal to a plain render`);
  assert(result.kept, `${c.name}: the saved answer must keep the streamed element (no fade out and in) ${result.leav}`);
  assert(shrink === 0, `${c.name}: shown text shrank ${shrink} times`);
  assert(past === 0, `${c.name}: page scrolled past its end on ${past} frames`);
  assert(maxStep < 48, `${c.name}: the conversation's end jumped ${maxStep}px on screen in one frame`);
  assert(back === 0, `${c.name}: the follower moved back up ${back}px`);
  assert(maxSpans < 150, `${c.name}: ${maxSpans} fading spans at once`);
  assert(Math.abs(result.bottomGap) <= 1, `${c.name}: not at the bottom after streaming (gap ${result.bottomGap})`);
  assert(errors.length === 0, `Streaming test errors:\n${errors.join("\n")}`);
  await page.close();
}

// The agent's own progress takes the live area's rows once the run of steps has updated it and while
// has steps: one line per top-level step, finished ones too, with its agents and its figure; once every step is done the tool steps are back.
async function runProgressTest(browser, baseUrl, outDir) {
  for (const scheme of ["light", "dark"]) {
    const page = await browser.newPage({ viewport: { width: 393, height: 852 }, colorScheme: scheme, deviceScaleFactor: 2 });
    const errors = [];
    page.on("pageerror", (e) => errors.push(`pageerror: ${e.message}`));
    await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
    await page.waitForTimeout(300);
    const r = await page.evaluate(async () => {
      const send = (m) => window.SwarmChat.receive(Object.assign({ type: "patch", sessionId: "demo-chat-1" }, m));
      const wait = (ms) => new Promise((res) => setTimeout(res, ms));
      const rows = () => [...document.querySelectorAll(".live-area .live-row:not(.leaving)")].map((x) => x.textContent.trim());
      const step = (id, title, status, more) => Object.assign({ id, title, status, updated: Date.now() / 1000 }, more);
      const progress = (third) => ({ groups: [{ title: "WorldBench Core-80 基准", steps: [
        step("1", "冻结 Core-80 原料", "completed", { involved: ["freeze"], path: "/work/core80/manifest.json" }),
        step("2", "合成 80 个环境", "working", { involved: ["synth", "verify"], count: { current: 52, total: 80, unit: "个环境" } }),
        step("2a", "第一波", "working", { indent: 1 }),
        step("3", "基准跑分", third, { involved: ["bench"], eta: new Date().setHours(14, 30, 0, 0) / 1000 }),
        step("4", "人工抽检 20 个", "cancelled"),
        step("5", "撰写结果报告", "pending", { involved: ["writer"] }),
        step("6", "发布", "pending"),
      ] }] });
      send({ state: "working", members: [
        { name: "synth", conversation: "c1", color: "#3b93f0", shape: "nuage", face: "neutre", brief: "合成环境" },
        { name: "verify", conversation: "c2", color: "#2fbfa0", shape: "hexagone", face: "neutre", brief: "核对产出" },
        { name: "bench", conversation: "c3", color: "#8b5cf6", shape: "capsule", face: "neutre" },
        { name: "writer", conversation: "c4", color: "#e152b0", shape: "triangle", face: "neutre" },
      ], upsert: [
        { id: "u950", ord: 950, kind: "user", ts: Date.now() / 1000 - 65, text: "跑一遍 Core-80" },
        { id: "t951", ord: 951, kind: "tool", tool: { name: "run_command", icon: "terminal", act: ["Run", "Run"], detail: "pytest core80", status: "done" } },
      ] });
      await wait(200);
      const before = rows();
      send({ progress: progress("working") });
      await wait(400);
      const untouched = rows();
      send({ upsert: [{ id: "t952", ord: 952, kind: "tool", tool: { icon: "checklist", act: ["Update progress", "Update progress"], detail: "WorldBench Core-80 基准", status: "done" } }] });
      await wait(2600);
      const shown = [...document.querySelectorAll(".live-area .progress-row:not(.leaving) .progress-title")].map((x) => x.textContent);
      const sizes = [...new Set([...document.querySelectorAll(".live-area .progress-row .glyph")].map((g) => `${g.getBoundingClientRect().width}x${g.getBoundingClientRect().height}`))];
      const tall = document.querySelector(".live-area").getBoundingClientRect().height;
      document.querySelectorAll(".live-area .progress-row")[1].click();
      await wait(300);
      const tallAfter = document.querySelector(".live-area").getBoundingClientRect().height;
      const head = rows()[0];
      const marks = document.querySelectorAll(".live-area .progress-marks svg").length;
      const outs = document.querySelectorAll(".live-area .progress-out").length;
      return { before, untouched, shown, head, marks, outs, sizes, tall, tallAfter };
    });
    await page.screenshot({ path: path.join(outDir, `progress-${scheme}.png`) });
    const after = await page.evaluate(async () => {
      const send = (m) => window.SwarmChat.receive(Object.assign({ type: "patch", sessionId: "demo-chat-1" }, m));
      send({ progress: { groups: [{ title: "x", steps: [{ id: "1", title: "done", status: "completed" }] }] } });
      await new Promise((res) => setTimeout(res, 1500));
      return [...document.querySelectorAll(".live-area .live-row:not(.leaving)")].map((x) => x.textContent.trim());
    });
    assert(/pytest core80/.test(r.before[0]), `the turn's step shows on the avatar's line: ${JSON.stringify(r.before)}`);
    assert(/pytest core80/.test(r.untouched[0]) && !r.untouched.some((x) => /Core-80 原料/.test(x)), `steps that did not update the progress stay: ${JSON.stringify(r.untouched)}`);
    assert(r.shown.length === 6, `every top-level step, finished and cancelled too: ${JSON.stringify(r.shown)}`);
    assert(r.shown[0] === "冻结 Core-80 原料" && r.shown[1] === "合成 80 个环境" && r.shown[2] === "基准跑分" && r.shown[5] === "发布", `rows: ${JSON.stringify(r.shown)}`);
    assert(r.sizes.length === 1 && r.sizes[0] === "16x16", `every state mark is one size: ${r.sizes}`);
    assert(r.tall === r.tallAfter, `a step does not open in the conversation, the card keeps its height: ${r.tall} ${r.tallAfter}`);
    assert(r.outs === 1, `a step's output is one small icon on its line: ${r.outs}`);
    assert(/Update progress/.test(r.head), `the avatar's line keeps the newest entry above the progress: ${r.head}`);
    assert(r.marks === 4, `each step's agents sit on its line: ${r.marks}`);
    assert(after.length === 2 && /done/.test(after[1]), `a progress with every step done still shows: ${JSON.stringify(after)}`);
    assert(errors.length === 0, `progress test errors:\n${errors.join("\n")}`);
    await page.close();
  }
  console.log("progress test: PASSED");
}

// The live area: the agent's avatar and six lines beside and under it, newest at the top (on the
// avatar's line), one line per entry: a send phase, a tool step, or a thought paragraph shown by its
// **heading** or first sentence. Entries come in at a steady pace whatever the real gaps: a step
// every 3 s, a thought line 5 s. An answer shows at once, without waiting for what the area still
// had queued.
// A turn that fails before saying anything ends inside its card: the error is the newest line, in
// red, on the same card that showed the steps; no separate red line under it.
async function runFailureTest(browser, baseUrl) {
  const page = await browser.newPage({ viewport: { width: 393, height: 852 }, colorScheme: "light" });
  const errors = [];
  page.on("pageerror", (e) => errors.push(`pageerror: ${e.message}`));
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(300);
  const r = await page.evaluate(async () => {
    const send = (m) => window.SwarmChat.receive(Object.assign({ type: "patch", sessionId: "demo-chat-1" }, m));
    const wait = (ms) => new Promise((res) => setTimeout(res, ms));
    const rows = () => [...document.querySelectorAll(".live-area .live-row:not(.leaving)")];
    send({ state: "working", working: true, upsert: [{ id: "u960", ord: 960, kind: "user", ts: Date.now() / 1000 - 5, text: "Go on" }] });
    await wait(100);
    send({ upsert: [{ id: "t961", ord: 961, kind: "tool", ts: Date.now() / 1000, tool: { name: "run_command", icon: "terminal", act: ["Run", "Run"], detail: "make", status: "running" } }] });
    await wait(1500);
    const card = document.querySelector("[data-slot='blocks'] > [data-block-id='live']");
    // A reply with no words yet does not make the card give way.
    send({ upsert: [{ id: "live961a", ord: 1.9e9, kind: "agent", live: true, text: " " }] });
    await wait(200);
    const heldForWords = Boolean(document.querySelector(".live-area:not(.rest)")) && rows().some((x) => x.textContent.includes("make"));
    send({ remove: ["live961a"] });
    await wait(100);
    send({ state: "idle", working: false, upsert: [{ id: "live962", ord: 2100000962, kind: "error", live: true, ts: Date.now() / 1000, text: "agy restarted" }] });
    await wait(3500);
    const after = document.querySelector("[data-slot='blocks'] > [data-block-id='live']");
    const head = rows()[0];
    return {
      same: Boolean(card && after === card),
      heldForWords,
      headError: Boolean(head && head.classList.contains("live-error") && head.textContent.includes("agy restarted")),
      running: rows().filter((x) => x.classList.contains("running")).length,
      redLine: document.querySelectorAll(".block-failure").length,
      tool: rows().some((x) => x.textContent.includes("make")),
    };
  });
  await page.close();
  assert(errors.length === 0, `failure test errors: ${errors.join(", ")}`);
  assert(r.same, "the failed turn keeps the card it was working in");
  assert(r.heldForWords, "a reply with no words yet leaves the card working");
  assert(r.headError, `the error is the card's newest line, in red: ${JSON.stringify(r)}`);
  assert(r.tool, "the steps before the error stay in the card");
  assert(r.running === 0, "nothing in the card runs after the error");
  assert(r.redLine === 0, "no separate red line under the card");
  console.log("failure test: PASSED");
}

// A send phase that runs past its limit turns red instead of counting forever, and the page asks
// for the chat again once (it may have missed the turn's progress).
async function runPhaseTimeoutTest(browser, baseUrl) {
  const page = await browser.newPage({ viewport: { width: 393, height: 852 }, colorScheme: "light" });
  const errors = [];
  page.on("pageerror", (e) => errors.push(`pageerror: ${e.message}`));
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(300);
  const r = await page.evaluate(async () => {
    const send = (m) => window.SwarmChat.receive(Object.assign({ type: "patch", sessionId: "demo-chat-1" }, m));
    const wait = (ms) => new Promise((res) => setTimeout(res, ms));
    const rows = () => [...document.querySelectorAll(".live-area .live-row:not(.leaving)")];
    const reloads = () => (window.__swarmSent || []).filter((m) => m.action === "retryLoad").length;
    send({ state: "working", working: true, upsert: [{ id: "u980", ord: 980, kind: "user", live: true, ts: Date.now() / 1000, text: "hello" }] });
    await wait(400);
    const before = { head: rows()[0] ? rows()[0].textContent : "", error: rows().some((x) => x.classList.contains("live-error")) };
    const real = Date.now;
    Date.now = () => real() + 95000;
    await wait(600);
    const head = rows()[0];
    const after = { head: head ? head.textContent : "", error: Boolean(head && head.classList.contains("live-error")),
      running: rows().filter((x) => x.classList.contains("running")).length, reloads: reloads() };
    await wait(400);
    after.reloadsLater = reloads();
    // The turn's first step still moves the card on.
    send({ upsert: [{ id: "t981", ord: 981, kind: "tool", ts: Date.now() / 1000, tool: { name: "run_command", icon: "terminal", act: ["Run", "Run"], detail: "ls", status: "running" } }] });
    await wait(3500);
    Date.now = real;
    return { before, after, moved: rows().some((x) => x.textContent.includes("ls")) };
  });
  await page.close();
  assert(errors.length === 0, `phase timeout test errors: ${errors.join(", ")}`);
  assert(/Hand over/.test(r.before.head) && !r.before.error, `a fresh send shows Hand over: ${JSON.stringify(r)}`);
  assert(/Agent didn't pick it up/.test(r.after.head) && r.after.error && r.after.running === 0, `Hand over past its limit turns red: ${JSON.stringify(r)}`);
  assert(r.after.reloads === 1 && r.after.reloadsLater === 1, `the page asks for the chat again once: ${JSON.stringify(r)}`);
  assert(r.moved, `a late step still comes into the card: ${JSON.stringify(r)}`);
  console.log("phase timeout test: PASSED");
}

// Wait for model counts until the model itself writes something: a notice or another agent's
// message that comes in with the saved message does not end it. When the message was taken and
// answered between two looks (the app was away), it shows no time until agy's own comes, never 0ms.
async function runWaitForModelTest(browser, baseUrl) {
  const page = await browser.newPage({ viewport: { width: 393, height: 852 }, colorScheme: "light" });
  const errors = [];
  page.on("pageerror", (e) => errors.push(`pageerror: ${e.message}`));
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(300);
  const r = await page.evaluate(async () => {
    const send = (m) => window.SwarmChat.receive(Object.assign({ type: "patch", sessionId: "demo-chat-1" }, m));
    const wait = (ms) => new Promise((res) => setTimeout(res, ms));
    const text = (x) => [...x.children].filter((c) => !c.classList.contains("live-icon")).map((c) => c.textContent).join("|");
    const lines = () => [...document.querySelectorAll(".live-area .live-row:not(.leaving)")].map(text);
    const waitRow = () => lines().find((l) => l.startsWith("Wait for model")) || "";
    const now = () => Date.now() / 1000;
    // A send the device follows: the saved copy comes with a notice, the model is still to answer.
    send({ upsert: [{ id: "local1", ord: 3000000001, kind: "user", live: true, local: "sending", ts: now(), text: "first" }] });
    await wait(200);
    send({ state: "working", working: true, remove: ["local1"], upsert: [{ id: "live1", ord: 2050000001, kind: "user", live: true, ts: now(), text: "first" }] });
    await wait(300);
    send({ remove: ["live1"], upsert: [{ id: "u990", ord: 990, kind: "user", ts: now(), text: "first" },
      { id: "n991", ord: 991, kind: "note", ts: now(), text: "All your subagents were stopped." },
      { id: "t992", ord: 992, kind: "thought", live: true, ts: now(), text: "  " }] });
    await wait(300);
    const early = waitRow();
    await wait(1200);
    const later = waitRow();
    send({ state: "idle", working: false, upsert: [{ id: "a993", ord: 993, kind: "agent", ts: now(), text: "done" }] });
    await wait(400);
    // A send whose saved copy and first thought come in one update.
    send({ upsert: [{ id: "local2", ord: 3000000002, kind: "user", live: true, local: "sending", ts: now(), text: "second" }] });
    await wait(200);
    send({ state: "working", working: true, remove: ["local2"], upsert: [{ id: "live2", ord: 2050000002, kind: "user", live: true, ts: now(), text: "second" }] });
    await wait(1100);
    send({ remove: ["live2"], upsert: [{ id: "u994", ord: 994, kind: "user", ts: now(), text: "second" },
      { id: "t995", ord: 995, kind: "thought", live: true, ts: now(), text: "**Checking the numbers**\n\nThe totals differ." }] });
    await wait(200);
    const blind = waitRow();
    send({ upsert: [{ id: "u994", ord: 994, kind: "user", ts: now(), text: "second", ttft: 8.1, pendingSecs: 0.1, prepSecs: 2.4 }] });
    await wait(200);
    return { early, later, blind, told: waitRow() };
  });
  await page.close();
  assert(errors.length === 0, `wait for model test errors: ${errors.join(", ")}`);
  const ms = (line) => { const m = /\|([\d.]+)(ms|s)$/.exec(line); return m ? parseFloat(m[1]) * (m[2] === "s" ? 1000 : 1) : -1; };
  assert(ms(r.early) >= 0 && ms(r.later) - ms(r.early) >= 900, `a notice or an empty step does not stop the clock: ${JSON.stringify(r)}`);
  assert(/^Wait for model\|\|$/.test(r.blind), `a wait the device did not see shows no time, not 0ms: ${JSON.stringify(r)}`);
  assert(/\|8\.1s$/.test(r.told), `agy's own time to first token fills it in: ${JSON.stringify(r)}`);
  console.log("wait for model test: PASSED");
}

async function runStopTest(browser, baseUrl, outDir) {
  const page = await browser.newPage({ viewport: { width: 393, height: 852 }, colorScheme: "dark", deviceScaleFactor: 2 });
  const errors = [];
  page.on("pageerror", (e) => errors.push(`pageerror: ${e.message}`));
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(300);
  const r = await page.evaluate(async () => {
    const send = (m) => window.SwarmChat.receive(Object.assign({ type: "patch", sessionId: "demo-chat-1" }, m));
    const wait = (ms) => new Promise((res) => setTimeout(res, ms));
    const rows = () => [...document.querySelectorAll(".live-area .live-row:not(.leaving)")];
    const text = (r) => [...r.children].filter((c) => !c.classList.contains("live-icon")).map((c) => c.textContent).join("").trim();
    const btn = () => document.querySelector(".send-btn");
    window.SwarmChat.receive({ type: "command", name: "clearDraft" });
    send({ state: "working", working: true, upsert: [{ id: "u970", ord: 970, kind: "user", ts: Date.now() / 1000 - 3, text: "gdrive" }] });
    await wait(400);
    const before = { kind: btn().dataset.kind, disabled: btn().disabled };
    btn().click();
    await wait(80);
    const stopping = { head: rows()[0] ? text(rows()[0]) : "", running: rows()[0] && rows()[0].classList.contains("running"),
      kind: btn().dataset.kind, disabled: btn().disabled, spinner: Boolean(btn().querySelector(".spinner")) };
    const frozen = rows().slice(1).filter((x) => x.classList.contains("running")).length;
    await wait(300);
    send({ state: "idle", working: false });
    await wait(400);
    const stopped = { head: rows()[0] ? text(rows()[0]) : "", running: rows().filter((x) => x.classList.contains("running")).length,
      kind: btn().dataset.kind, card: Boolean(document.querySelector(".live-area:not(.rest)")) };
    return { before, stopping, frozen, stopped };
  });
  await page.screenshot({ path: path.join(outDir, "stop-stopped.png") });
  // The next message starts a turn without it.
  const next = await page.evaluate(async () => {
    const send = (m) => window.SwarmChat.receive(Object.assign({ type: "patch", sessionId: "demo-chat-1" }, m));
    const wait = (ms) => new Promise((res) => setTimeout(res, ms));
    send({ state: "working", working: true, upsert: [{ id: "u972", ord: 972, kind: "user", ts: Date.now() / 1000, text: "again" }] });
    await wait(400);
    return [...document.querySelectorAll(".live-area .live-row:not(.leaving)")].some((x) => /Stop/.test(x.textContent));
  });
  await page.close();
  assert(errors.length === 0, `stop test errors: ${errors.join(", ")}`);
  assert(r.before.kind === "stop" && !r.before.disabled, `working shows the stop button: ${JSON.stringify(r.before)}`);
  assert(/^Stopping/.test(r.stopping.head) && r.stopping.running, `pressing Stop puts Stopping on the avatar's line at once: ${JSON.stringify(r.stopping)}`);
  assert(r.stopping.spinner && r.stopping.disabled, `the stop button spins while stopping: ${JSON.stringify(r.stopping)}`);
  assert(r.frozen === 0, "the send's phases stop counting");
  assert(/^Stopped/.test(r.stopped.head) && r.stopped.running === 0 && r.stopped.card, `once over the card keeps Stopped: ${JSON.stringify(r.stopped)}`);
  assert(r.stopped.kind === "send", `the button is back to send: ${JSON.stringify(r.stopped)}`);
  assert(!next, "the next turn's card has no stop line");
  console.log("stop test: PASSED");
}

async function runThinkingTest(browser, baseUrl) {
  const page = await browser.newPage({ viewport: { width: 393, height: 852 }, colorScheme: "light" });
  const errors = [];
  page.on("pageerror", (e) => errors.push(`pageerror: ${e.message}`));
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(300);
  const r = await page.evaluate(async () => {
    const send = (m) => window.SwarmChat.receive(Object.assign({ type: "patch", sessionId: "demo-chat-1" }, m));
    const wait = (ms) => new Promise((res) => setTimeout(res, ms));
    const rows = () => [...document.querySelectorAll(".live-area .live-row:not(.leaving)")];
    // A row's text without its icon (a Material Symbols ligature).
    const text = (r) => [...r.children].filter((c) => !c.classList.contains("live-icon")).map((c) => c.textContent).join("").trim();
    const lines = () => rows().map(text);
    const headLine = () => lines()[0] || "";
    const think = (id, ord, text) => send({ upsert: [{ id, ord, kind: "thought", live: true, text }] });
    const tool = (id, ord) => send({ upsert: [{ id, ord, kind: "tool", tool: { name: "run_command", icon: "terminal", act: ["Run", "Run"], detail: `pytest ${id}`, status: "running" } }] });
    const heights = () => rows().map((r) => Math.round(r.getBoundingClientRect().height));
    send({ state: "working", look: { shape: "cercle", face: "attentif", color: "#5E6AD2", state: "working", pose: "" },
      upsert: [{ id: "u950", ord: 950, kind: "user", ts: Date.now() / 1000 - 65, text: "Plan it" }] });
    await wait(100);
    const opened = lines();
    think("live951", 951, "**Reading the request**\n\nThe user wants a plan.");
    await wait(150);
    const first = headLine();
    const height = Math.round(document.querySelector(".live-area").getBoundingClientRect().height);
    const outline = () => parseFloat(getComputedStyle(document.querySelector(".live-area"), "::before").height);
    await wait(400);
    const outlineFirst = outline();
    const avatar = (() => {
      const a = document.querySelector(".live-area .live-avatar svg");
      const area = document.querySelector(".live-area").getBoundingClientRect();
      if (!a) return null;
      const b = a.getBoundingClientRect();
      const icon = rows()[0].querySelector(".live-icon").getBoundingClientRect();
      return { cx: Math.round(b.left + b.width / 2 - area.left), cy: Math.round(b.top + b.height / 2 - area.top), size: Math.round(b.width),
        right: Math.round(b.right - area.left), iconLeft: Math.round(icon.left - area.left), iconY: Math.round(icon.top + icon.height / 2 - area.top) };
    })();
    think("live951", 951, "**Reading the request**\n\nThe user wants a plan.\n\n**Drafting the steps**\n\nFirst I'll");
    await wait(300);
    const held = headLine();
    await wait(4600);
    const second = headLine();
    // A paragraph without a heading shows its first sentence, once that sentence is whole.
    think("live952", 951.5, "Looking at the files first, since the configs");
    await wait(1800);
    const partial = headLine();
    think("live952", 951.5, "Looking at the files first, since the configs differ. Then I compare them line by line, which takes a while.");
    await wait(3800);
    const sentence = headLine();
    const shimmerAlone = rows()[0].classList.contains("running") && rows().filter((r) => r.classList.contains("running")).length === 1;
    tool("tool953", 952);
    await wait(4800);
    const withTool = headLine();
    const shimmerAfter = rows().slice(1).some((r) => r.classList.contains("running"));
    tool("tool954", 953); tool("tool955", 954); tool("tool956", 955);
    // Three at once come in 3 s apart.
    const count = () => lines().filter((t) => t.includes("pytest")).length;
    await wait(100);
    const c0 = count();
    await wait(1400);
    const oneByOne = count() - c0;
    await wait(7600);
    const pushed = lines();
    const rowHeights = heights();
    const style = getComputedStyle(document.querySelector(".live-area"), "::before");
    const look = { bg: style.backgroundColor, border: style.borderTopWidth };
    const outlineFull = outline();
    // Saving the thoughts (new ids, the saved copy slimmed to one paragraph per section) keeps every line.
    send({ remove: ["live951", "live952"], upsert: [
      { id: "s951t", ord: 951, kind: "thought", text: "**Reading the request**\n\n**Drafting the steps**" },
      { id: "s952t", ord: 951.5, kind: "thought", text: "Looking at the files first, since the configs differ. Then I compare them line by line, which takes a while." }] });
    await wait(300);
    const saved = lines();
    // An answer shows at once, whatever the area still had queued.
    tool("tool957", 956); tool("tool958", 957);
    await wait(50);
    send({ upsert: [{ id: "ans959", ord: 958, kind: "agent", live: true, text: "Here is the plan." }] });
    await wait(300);
    const answer = { area: Boolean(document.querySelector(".live-area:not(.rest)")), rest: Boolean(document.querySelector(".live-area.rest .live-avatar svg")) && !document.querySelector(".live-area.rest .live-row:not(.leaving)"), text: [...document.querySelectorAll(".agent-body")].some((el) => el.textContent.includes("Here is")) };
    return { answer, saved, opened, first, height, outlineFirst, outlineFull, avatar, held, second, partial, sentence, shimmerAlone, withTool, shimmerAfter, oneByOne, pushed, rowHeights, look };
  });
  assert(r.opened.length === 3 && /^Wait for model/.test(r.opened[0]) && /^Hand over/.test(r.opened[1]) && /^Send/.test(r.opened[2]),
    `the send's phases come in at the top, newest by the avatar: ${JSON.stringify(r.opened)}`);
  assert(r.first === "Reading the request", `a paragraph with a heading shows the heading, on the avatar's line: ${r.first}`);
  assert(r.height >= 162 && r.height <= 168, `the live area is six lines tall plus the pane padding (${r.height}px)`);
  assert(r.avatar && r.avatar.size === 32 && Math.abs(r.avatar.cx - 22) <= 1 && Math.abs(r.avatar.cy - 22) <= 1,
    `the avatar's circle is concentric with the pane's corner: ${JSON.stringify(r.avatar)}`);
  assert(r.avatar.iconLeft >= r.avatar.right + 6 && Math.abs(r.avatar.iconY - 22) <= 1,
    `the rows, icons first, sit right of the avatar, the newest on its line: ${JSON.stringify(r.avatar)}`);
  assert(r.held === "Reading the request" && r.second === "Drafting the steps", `a thought line stays a while before the next comes in: ${JSON.stringify(r)}`);
  assert(r.partial === "Drafting the steps", `a first sentence still being written waits: ${r.partial}`);
  assert(r.sentence === "Looking at the files first, since the configs differ." && r.shimmerAlone, `a paragraph shows its first sentence, shimmering while newest: ${JSON.stringify(r)}`);
  assert(r.withTool === "Runpytest tool953" && !r.shimmerAfter, `a step comes in on top of the thought, which stops shimmering: ${JSON.stringify(r)}`);
  assert(r.oneByOne <= 1, `tools started together come in one by one, never two within a beat: ${r.oneByOne}`);
  assert(r.rowHeights.every((h) => h === 24), `every entry is one line: ${JSON.stringify(r.rowHeights)}`);
  assert(r.pushed.length === 6 && r.pushed[0].includes("tool956") && r.pushed[5] === "Drafting the steps",
    `six lines, newest on top, the oldest pushed out past the bottom edge: ${JSON.stringify(r.pushed)}`);
  assert(JSON.stringify(r.saved) === JSON.stringify(r.pushed), `saved thoughts keep one line per paragraph, in place: ${JSON.stringify(r.saved)}`);
  assert(r.look.bg === "rgba(0, 0, 0, 0)" && parseFloat(r.look.border) > 0, `the pane is a grey outline on a clear background: ${JSON.stringify(r.look)}`);
  assert(r.outlineFirst < r.height - 40 && Math.abs(r.outlineFull - r.height) <= 2,
    `the outline starts as tall as its first lines and grows to all six, the room below kept: ${r.outlineFirst} -> ${r.outlineFull} of ${r.height}`);
  assert(!r.answer.area && r.answer.text, `an answer replaces the area at once: ${JSON.stringify(r.answer)}`);
  assert(r.answer.rest, `the avatar stays under the answer, resting with no lines: ${JSON.stringify(r.answer)}`);
  assert(errors.length === 0, errors.join("\n"));
  await page.close();
  console.log("thinking test: PASSED");
}

// The app shows the last 80 items: a new item at the bottom also drops the first one. That must
// animate like any new item and keep the bottom, not render as "older messages loaded above".
async function runWindowTest(browser, baseUrl) {
  const page = await browser.newPage({ viewport: { width: 393, height: 852 }, colorScheme: "light" });
  const errors = [];
  page.on("pageerror", (e) => errors.push(`pageerror: ${e.message}`));
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(300);
  const r = await page.evaluate(async () => {
    const wait = (ms) => new Promise((res) => setTimeout(res, ms));
    const items = [];
    for (let i = 0; i < 80; i += 1) items.push({ id: `w${i}`, ord: 1000 + i, kind: i % 2 ? "agent" : "user", text: `Message ${i} with some words to wrap the line.` });
    window.SwarmChat.receive({ type: "setSession", sessionId: "win", title: "Window", items });
    await wait(300);
    window.scrollTo(0, document.documentElement.scrollHeight);
    await wait(200);
    const samples = [];
    let on = true;
    // Each frame as painted (see runStreamingTest): what the new item grows by in a frame is
    // scrolled at once (build 271), so the reader sees the end of the conversation stay put.
    const probe = document.body.appendChild(document.createElement("div"));
    probe.style.cssText = "position:fixed;left:0;top:0;height:1px;width:1px;pointer-events:none";
    const lastShown = () => [...document.querySelectorAll("[data-slot='blocks'] > [data-block-id]:not(.leaving):not(.kept)")].pop();
    const ro = new ResizeObserver(() => {
      const end = lastShown();
      samples.push({ y: window.scrollY, h: document.documentElement.scrollHeight, max: document.documentElement.scrollHeight - window.innerHeight, end: end ? end.getBoundingClientRect().bottom : 0 });
    });
    ro.observe(probe);
    const tick = () => { probe.style.width = probe.style.width === "1px" ? "2px" : "1px"; if (on) requestAnimationFrame(tick); };
    requestAnimationFrame(tick);
    window.SwarmChat.receive({ type: "patch", sessionId: "win", remove: ["w0"], upsert: [{ id: "w80", ord: 1080, kind: "user", text: "A new prompt at the bottom." }] });
    await wait(40);
    const el = document.querySelector('[data-block-id="w80"]');
    const animated = Boolean(el && el.getAnimations().length);
    await wait(600);
    on = false;
    ro.disconnect();
    probe.remove();
    let maxStep = 0;
    let shrink = 0;
    for (let i = 1; i < samples.length; i += 1) {
      maxStep = Math.max(maxStep, Math.abs(samples[i].end - samples[i - 1].end));
      shrink = Math.max(shrink, samples[i - 1].h - samples[i].h);
    }
    const last = samples[samples.length - 1];
    const kept = document.querySelectorAll('[data-block-id="w0"].kept').length;
    // Sending a three-line prompt: the composer shrinks back to one line, and the transcript must
    // not drop by that height in one frame.
    const input = document.querySelector(".composer-input");
    input.focus();
    document.execCommand("insertText", false, "one\ntwo\nthree");
    await wait(400);
    window.scrollTo(0, document.documentElement.scrollHeight);
    await wait(300);
    const lastBlock = () => [...document.querySelectorAll("[data-slot='blocks'] > div")].filter((e) => !e.classList.contains("kept")).pop();
    const ref = lastBlock();
    const tops = [];
    on = true;
    const tick2 = () => { tops.push(ref.getBoundingClientRect().top); if (on) requestAnimationFrame(tick2); };
    requestAnimationFrame(tick2);
    document.querySelector(".send-btn").click();
    await wait(500);
    on = false;
    let sendStep = 0;
    for (let i = 1; i < tops.length; i += 1) sendStep = Math.max(sendStep, Math.abs(tops[i] - tops[i - 1]));
    return { animated, maxStep, shrink, kept, sendStep, gap: last.max - last.y };
  });
  assert(r.shrink <= 0, `the page got ${r.shrink}px shorter above the reader when the window moved on`);
  assert(r.kept === 1, "the dropped first block stays in place");
  assert(r.sendStep < 20, `sending moved the transcript ${r.sendStep}px in one frame`);
  assert(r.animated, "a new item that moves the window on still grows in");
  assert(r.maxStep < 48, `the conversation's end moved ${r.maxStep}px on screen in one frame when the window moved on`);
  assert(Math.abs(r.gap) <= 1, `bottom kept after the window moved (gap ${r.gap})`);
  assert(errors.length === 0, errors.join("\n"));
  await page.close();
  console.log(`window test: PASSED (max end step ${r.maxStep.toFixed(1)}px, send step ${r.sendStep.toFixed(1)}px)`);
}

// At the bottom of a chat on an iPhone, the last line keeps clear of the composer.
async function runBottomLayoutTest(browser, baseUrl) {
  const page = await browser.newPage({ viewport: { width: 393, height: 852 }, colorScheme: "light" });
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
  await page.evaluate(() => { document.documentElement.style.setProperty("--safe-top", "116px"); document.documentElement.style.setProperty("--safe-bottom", "34px"); });
  await page.waitForTimeout(400);
  const r = await page.evaluate(async () => {
    const wait = (ms) => new Promise((res) => setTimeout(res, ms));
    window.scrollTo(0, document.documentElement.scrollHeight);
    await wait(400);
    const dock = document.getElementById("composer-dock");
    const glass = [...dock.querySelectorAll("*")].map((e) => e.getBoundingClientRect()).filter((q) => q.height > 0);
    const composerTop = Math.min(...glass.map((q) => q.top));
    window.dispatchEvent(new Event("touchstart"));
    window.scrollTo(0, 0);
    await wait(30);
    window.dispatchEvent(new Event("touchend"));
    await wait(300);
    return { composerTop, dockHeight: dock.getBoundingClientRect().height,
      dockVar: getComputedStyle(document.documentElement).getPropertyValue("--dock-height"),
      rootPad: parseFloat(getComputedStyle(document.getElementById("root")).paddingBottom) };
  });
  assert(Math.abs(parseFloat(r.dockVar) - r.dockHeight) < 1, `--dock-height ${r.dockVar} must follow the dock's height ${r.dockHeight} after the safe area changes`);
  assert(r.rootPad >= r.dockHeight + 16, `transcript bottom padding ${r.rootPad} must clear the composer (${r.dockHeight})`);
  // A pull past the bottom springs back natively: after the finger lifts, the follower leaves the
  // page alone while it still scrolls by itself, then glides to the bottom once it is still.
  const rel = await page.evaluate(async () => {
    const wait = (ms) => new Promise((res) => setTimeout(res, ms));
    const frame = () => new Promise((res) => requestAnimationFrame(res));
    const max = () => document.documentElement.scrollHeight - window.innerHeight;
    window.scrollTo(0, max());
    await wait(300);
    window.dispatchEvent(new Event("touchstart"));
    window.dispatchEvent(new Event("touchend"));
    const grow = document.createElement("div");
    grow.style.height = "1px";
    document.getElementById("root").appendChild(grow);
    let moved = 0;
    const until = performance.now() + 300;
    while (performance.now() < until) {
      const want = max() - 30;
      window.scrollTo(0, want);
      grow.style.height = `${parseFloat(grow.style.height) + 2}px`;
      await frame();
      await frame();
      moved = Math.max(moved, Math.abs(window.scrollY - want));
    }
    await wait(900);
    const left = max() - window.scrollY;
    grow.remove();
    return { moved, left };
  });
  assert(rel.moved < 1, `follower must not fight the page while it settles after a touch (moved ${rel.moved}px)`);
  assert(rel.left < 1, `follower must reach the bottom once the page is still (${rel.left}px left)`);
  console.log("bottom layout test: PASSED");
  await page.close();
}

// 到底后继续滚 (app-bugs#2): on a Mac, scrolling on past the bottom rubber-bands the page. WebKit then
// reports the overshoot as both the scroll position and visualViewport.offsetTop while it keeps fixed
// boxes on screen itself, so --vv-top must leave it out or the composer sinks below the window.
// Chromium has no rubber band: the page gets a stand-in visualViewport and scroll position.
async function runOverscrollDockTest(browser, baseUrl) {
  const page = await browser.newPage({ viewport: { width: 1140, height: 640 }, colorScheme: "light" });
  await page.addInitScript(() => {
    const fake = new EventTarget();
    fake.offsetTop = 0;
    fake.offsetLeft = 0;
    fake.pageTop = 0;
    fake.pageLeft = 0;
    fake.scale = 1;
    Object.defineProperty(fake, "width", { get: () => window.innerWidth });
    Object.defineProperty(fake, "height", { get: () => window.innerHeight });
    Object.defineProperty(window, "visualViewport", { get: () => fake, configurable: true });
    window.__fakeVV = fake;
  });
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=mac`, { waitUntil: "networkidle" });
  await page.waitForTimeout(400);
  const r = await page.evaluate(async () => {
    const frames = async (n) => { for (let i = 0; i < n; i++) await new Promise((res) => requestAnimationFrame(res)); };
    const se = document.scrollingElement;
    const vv = window.__fakeVV;
    window.scrollTo(0, se.scrollHeight);
    await frames(10);
    const max = se.scrollHeight - window.innerHeight;
    const dock = document.getElementById("composer-dock");
    const vvTop = () => getComputedStyle(document.documentElement).getPropertyValue("--vv-top").trim() || "0px";
    const sinks = [];
    for (const over of [30, 104, 60, 0]) {
      Object.defineProperty(se, "scrollTop", { get: () => max + over, configurable: true });
      vv.offsetTop = over;
      vv.dispatchEvent(new Event("scroll"));
      await frames(3);
      sinks.push({ over, below: dock.getBoundingClientRect().bottom - window.innerHeight, vvTop: vvTop() });
    }
    delete se.scrollTop;
    vv.offsetTop = 60;
    document.dispatchEvent(new FocusEvent("focusin"));
    await frames(3);
    const reveal = vvTop();
    vv.offsetTop = 0;
    vv.dispatchEvent(new Event("scroll"));
    await frames(3);
    return { max, sinks, reveal, after: vvTop() };
  });
  assert(r.max > 0, `the demo chat must scroll (max ${r.max})`);
  for (const s of r.sinks) {
    assert(s.below <= 0.5, `scrolled ${s.over}px past the bottom, the composer must stay in the window (sank ${s.below}px, --vv-top ${s.vvTop})`);
  }
  assert(r.reveal === "60px", `a focus reveal inside the page must still be compensated (--vv-top ${r.reveal})`);
  assert(r.after === "0px", `--vv-top must return to 0 (${r.after})`);
  console.log("overscroll dock test: PASSED");
  await page.close();
}

// Code blocks wrap instead of scrolling sideways, keep their copy button, and are highlighted.
// A picture in your message takes its final size before it loads (from the w/h the runner or the
// composer sends), so the conversation keeps its length while it downloads (the user, build 353).
function solidPng(w, h) {
  const zlib = require("zlib");
  const crcTable = Array.from({ length: 256 }, (_, n) => {
    let c = n;
    for (let k = 0; k < 8; k += 1) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    return c >>> 0;
  });
  const crc = (buf) => { let c = 0xffffffff; for (const b of buf) c = crcTable[(c ^ b) & 0xff] ^ (c >>> 8); return (c ^ 0xffffffff) >>> 0; };
  const chunk = (type, data) => {
    const len = Buffer.alloc(4); len.writeUInt32BE(data.length);
    const td = Buffer.concat([Buffer.from(type), data]);
    const c = Buffer.alloc(4); c.writeUInt32BE(crc(td));
    return Buffer.concat([len, td, c]);
  };
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4); ihdr[8] = 8; ihdr[9] = 2;
  const row = Buffer.concat([Buffer.from([0]), Buffer.alloc(w * 3, 0x55)]);
  const raw = Buffer.concat(Array.from({ length: h }, () => row));
  return Buffer.concat([Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk("IHDR", ihdr), chunk("IDAT", zlib.deflateSync(raw)), chunk("IEND", Buffer.alloc(0))]);
}

async function runImageBoxTest(browser, baseUrl, outDir) {
  for (const scheme of ["light", "dark"]) {
    const page = await webkitPage(browser, { viewport: { width: 393, height: 852 }, colorScheme: scheme });
    let release;
    const gate = new Promise((r) => { release = r; });
    const shapes = { "tall.png": [1206, 1370], "wide.png": [1600, 900], "small.png": [120, 90] };
    await page.route("**/slow/*.png", async (route) => {
      await gate;
      const name = route.request().url().split("/").pop();
      const [w, h] = shapes[name];
      await route.fulfill({ status: 200, contentType: "image/png", body: solidPng(w, h) });
    });
    await page.goto(`${baseUrl}/index.html?demo=none&platform=ios&theme=${scheme}`);
    await page.waitForFunction(() => window.SwarmChat);
    const items = [];
    Object.entries(shapes).forEach(([name, [w, h]], i) => {
      items.push({ id: `u${i}`, ord: i * 2 + 1, kind: "user", ts: 1795660000 + i * 20, text: `图 ${name}`,
        media: [{ id: `m${i}`, name, mime: "image/png", url: `slow/${name}`, thumbUrl: `slow/${name}`, w, h }] });
      items.push({ id: `a${i}`, ord: i * 2 + 2, kind: "agent", ts: 1795660010 + i * 20, text: "收到。".repeat(30) });
    });
    await page.evaluate((m) => window.SwarmChat.receive(m),
      { type: "setSession", sessionId: "img", title: "T", state: "idle", items });
    await page.waitForTimeout(400);
    const measure = () => page.evaluate(() => ({
      height: document.documentElement.scrollHeight,
      tiles: [...document.querySelectorAll(".user-media-tile")].map((t) => {
        const r = t.getBoundingClientRect();
        return [Math.round(r.width), Math.round(r.height)];
      }),
      loaded: [...document.querySelectorAll(".user-media-tile img")].filter((i) => i.complete && i.naturalWidth > 0).length,
    }));
    const before = await measure();
    assert(before.loaded === 0, `pictures must still be loading for this test (${before.loaded})`);
    release();
    await page.waitForFunction(() => [...document.querySelectorAll(".user-media-tile img")].every((i) => i.complete && i.naturalWidth > 0));
    await page.waitForTimeout(200);
    const after = await measure();
    assert(JSON.stringify(before.tiles) === JSON.stringify([[229, 260], [280, 158], [120, 90]]),
      `boxes take the picture's shape before it loads: ${JSON.stringify(before.tiles)}`);
    assert(JSON.stringify(before.tiles) === JSON.stringify(after.tiles),
      `boxes keep their size when the picture comes: ${JSON.stringify(before.tiles)} -> ${JSON.stringify(after.tiles)}`);
    assert(before.height === after.height, `the conversation keeps its length: ${before.height} -> ${after.height}`);
    if (outDir) await page.screenshot({ path: path.join(outDir, `image-box-${scheme}.png`) });
    await page.close();
  }
  console.log("image box test: PASSED (sized before loading, same length after)");
}

async function runCodeBlockTest(browser, baseUrl) {
  const page = await browser.newPage({ viewport: { width: 393, height: 852 }, colorScheme: "light" });
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(400);
  const r = await page.evaluate(() => {
    const blocks = [...document.querySelectorAll(".md-code")];
    const pres = blocks.map((b) => b.querySelector("pre"));
    return {
      blocks: blocks.length,
      overflow: Math.max(...pres.map((p) => p.scrollWidth - p.clientWidth)),
      wide: Math.max(...blocks.map((b) => b.getBoundingClientRect().right)),
      pageWidth: document.documentElement.clientWidth,
      bodyOverflow: document.documentElement.scrollWidth - document.documentElement.clientWidth,
      copies: document.querySelectorAll(".md-code [data-copy-code]").length,
      tokens: document.querySelectorAll(".md-code .tok-kw, .md-code .tok-str, .md-code .tok-com").length,
      lines: pres.map((p) => p.getBoundingClientRect().height),
    };
  });
  assert(r.blocks >= 2, `the demo transcript needs code blocks to check (${r.blocks})`);
  assert(r.overflow <= 1, `code must wrap, not scroll sideways (${r.overflow}px of overflow)`);
  assert(r.wide <= r.pageWidth + 1, `a code block must stay inside the page (${r.wide} > ${r.pageWidth})`);
  assert(r.bodyOverflow <= 1, `the page must not scroll sideways (${r.bodyOverflow}px)`);
  assert(r.copies === r.blocks, `every code block keeps its copy button (${r.copies} of ${r.blocks})`);
  assert(r.tokens > 0, "code is highlighted");
  console.log(`code block test: PASSED (${r.blocks} blocks, no sideways scroll)`);
  await page.close();
}

// Board runs: a failed call never renders as a post, so a worker whose first `add` failed and
// was tried again shows once, not twice.
// A working chat that a same-session resync shortens by thousands of points must never end up
// scrolled into the spacer: build 109 showed an empty chat until another chat was opened.
async function runBlankResyncTest(browser, baseUrl) {
  const page = await webkitPage(browser, { viewport: { width: 1100, height: 900 } });
  await page.goto(`${baseUrl}/index.html?demo=none&platform=mac`);
  await page.waitForFunction(() => window.SwarmChat);
  const para = Array.from({ length: 4 }, (_, i) => `段落 ${i}：这是一段很长的回复文本，用来撑高页面。`.repeat(3)).join("\n\n");
  const items = [];
  for (let o = 1; o <= 80; o += 1) {
    items.push(o % 2 ? { id: `u${o}`, ord: o, kind: "user", ts: 1795660000 + o * 10, text: `继续 ${o}` }
      : { id: `a${o}`, ord: o, kind: "agent", ts: 1795660005 + o * 10, text: para });
  }
  const session = (its) => ({ type: "setSession", sessionId: "blank", title: "T", state: "working", hasOlder: true, items: its });
  const measure = () => page.evaluate(() => {
    const floor = document.querySelector("#root > div[aria-hidden='true']:last-child");
    const content = document.documentElement.scrollHeight - (floor ? floor.offsetHeight : 0);
    const shown = [...document.querySelectorAll("[data-slot='blocks'] > div")].filter((el) => {
      const r = el.getBoundingClientRect();
      return r.height > 0 && r.bottom > 0 && r.top < innerHeight;
    }).length;
    return { blank: Math.round(scrollY + innerHeight - content), floor: floor ? floor.offsetHeight : 0, shown };
  });
  await page.evaluate((m) => window.SwarmChat.receive(m), session(items));
  await page.waitForTimeout(500);
  for (const its of [items.slice(0, 40), items.slice(0, 40), items.slice(0, 41)]) {
    await page.evaluate((m) => window.SwarmChat.receive(m), session(its));
    await page.waitForTimeout(500);
    const m = await measure();
    assert(m.shown > 0 && m.blank < 450, `resync left the chat blank: ${JSON.stringify(m)}`);
    assert(m.floor <= 900 * 0.4 + 1, `spacer taller than 40% of the screen: ${JSON.stringify(m)}`);
  }
  await page.close();
  console.log("blank resync test: PASSED");
}

// A table streaming in while the page follows the bottom must not shake. WebKit only: a new size
// container (the table's wrap) each frame put the scroll position back (build 122). Skipped when
// Playwright's WebKit is not installed.
async function runTableStreamTest(baseUrl) {
  let webkit;
  try {
    webkit = await playwright.webkit.launch();
  } catch (_) {
    console.log("table stream test: SKIPPED (no WebKit)");
    return;
  }
  try {
    const rows = Array.from({ length: 10 }, (_, i) => `| exp-${i} | 训练 ${i * 3} 步后 loss 降到 0.${40 - i} | 在 my-mac 上跑完，日志在 ~/runs/exp-${i}/train.log，峰值显存 ${20 + i} GB | ${i % 2 ? "通过" : "待复查，需要再看一下 checkpoint 和评测集的差异"} |`).join("\n");
    const TEXT = "结果汇总如下：\n\n| 实验 | 结果 | 说明 | 状态 |\n|---|---|---|---|\n" + rows + "\n\n以上就是全部。";
    for (const c of [{ name: "mac", platform: "mac", width: 1100, height: 900 }, { name: "iphone", platform: "ios", width: 393, height: 852 }]) {
      const page = await webkit.newPage({ viewport: { width: c.width, height: c.height } });
      await page.goto(`${baseUrl}/index.html?demo=chat&platform=${c.platform}`, { waitUntil: "networkidle" });
      await page.waitForTimeout(300);
      await page.evaluate(() => window.scrollTo(0, document.documentElement.scrollHeight));
      await page.waitForTimeout(300);
      const back = await page.evaluate(async (TEXT) => {
        let last = window.scrollY;
        let worst = 0;
        let on = true;
        const tick = () => {
          worst = Math.max(worst, last - window.scrollY);
          last = window.scrollY;
          if (on) requestAnimationFrame(tick);
        };
        requestAnimationFrame(tick);
        const send = (m) => window.SwarmChat.receive(Object.assign({ type: "patch", sessionId: "demo-chat-1" }, m));
        const wait = (ms) => new Promise((r) => setTimeout(r, ms));
        send({ state: "working", upsert: [{ id: "u899", ord: 899, kind: "user", text: "汇总一下" }] });
        await wait(300);
        for (let n = 0; n < TEXT.length;) {
          n = Math.min(TEXT.length, n + 6 + Math.floor(Math.random() * 10));
          send({ upsert: [{ id: "live900", ord: 900, kind: "agent", live: true, text: TEXT.slice(0, n) }] });
          await wait(125);
        }
        await wait(1000);
        on = false;
        return worst;
      }, TEXT);
      assert(back < 2, `table stream ${c.name}: the page jumped back ${back}px while following the bottom`);
      await page.close();
    }
    console.log("table stream test: PASSED");
  } finally {
    await webkit.close();
  }
}

// Opening another chat must land at its end without a visible scroll: no frame where the
// transcript's end sits off the bottom, even when something in the last answer finishes loading
// just after (build 126 glided there over 400 ms).
// The same agent shows the same mark wherever it appears on the page: in a chip in the text, in the
// board's rows and in the progress card, its badge follows the members' state the app sends (from
// AppModel.agentState, the one source), and no style hides the badge in one place but not another.
async function runAgentStateTest(browser, baseUrl) {
  const page = await webkitPage(browser, { viewport: { width: 1100, height: 900 } });
  await page.goto(`${baseUrl}/index.html?demo=none&platform=mac`, { waitUntil: "networkidle" });
  const worker = { name: "traj-fill", label: "1129 轨迹补充", conversation: "conv-traj", shape: "goutte", face: "neutre", color: "#FF9500" };
  const marks = () => page.evaluate(() => {
    const key = "goutte/neutre/#FF9500";
    return [...document.querySelectorAll(".bloub-badge[data-bb]")].filter((b) => b.dataset.bb === key && !b.closest(".live-avatar")).map((b) => {
      const spin = b.querySelector(".bloub-spin"), ask = b.querySelector(".bloub-ask");
      const shown = (el) => Boolean(el) && el.getBoundingClientRect().width > 0 && getComputedStyle(el).visibility !== "hidden";
      const where = b.closest(".member-ref") ? "chip" : b.closest(".board-who") ? "board" : b.closest(".progress-marks") ? "progress" : "other";
      return { where, spin: shown(spin), ask: shown(ask) };
    });
  });
  await page.evaluate((w) => {
    window.SwarmChat.receive({ type: "setSession", sessionId: "coord", state: "idle", hasOlder: false,
      members: [Object.assign({ state: "working", pose: "" }, w)],
      items: [{ id: "s1", ord: 1, kind: "agent", ts: 1763700000,
        text: "已让 [1129 轨迹补充](conversation://conv-traj) 按方案 A 生成，`traj-fill` 跑完告诉你。" }] });
  }, worker);
  await page.waitForTimeout(200);
  const working = await marks();
  assert(working.length >= 2 && working.every((m) => m.spin && !m.ask), `Working agent: every mark spins: ${JSON.stringify(working)}`);

  await page.evaluate((w) => {
    window.SwarmChat.receive({ type: "patch", sessionId: "coord", members: [Object.assign({ state: "waiting", pose: "" }, w)] });
  }, worker);
  await page.waitForTimeout(200);
  const idle = await marks();
  assert(idle.length === working.length && idle.every((m) => !m.spin && !m.ask), `Idle agent: no mark spins: ${JSON.stringify(idle)}`);

  await page.evaluate((w) => {
    window.SwarmChat.receive({ type: "patch", sessionId: "coord", members: [Object.assign({ state: "asking", pose: "" }, w)] });
  }, worker);
  await page.waitForTimeout(200);
  const asking = await marks();
  assert(asking.every((m) => m.ask && !m.spin), `Asking agent: every mark has the dot: ${JSON.stringify(asking)}`);

  // Only the conversation's own avatar in its live card leaves the badge out (its row says what it does).
  const hiding = await page.evaluate(() => {
    const out = [];
    for (const sheet of document.styleSheets) {
      let rules;
      try { rules = sheet.cssRules; } catch (_) { continue; }
      for (const r of rules) {
        if (r.selectorText && /bloub-(badge|spin|ask)/.test(r.selectorText) && /display:\s*none|visibility:\s*hidden|opacity:\s*0[;\s]/.test(r.cssText)) out.push(r.selectorText);
      }
    }
    return out;
  });
  assert(hiding.every((sel) => sel === ".live-avatar .bloub-badge"), `No place hides an agent's badge: ${JSON.stringify(hiding)}`);

  // Working after it wrote text: the card under the text says so (after a moment, in case the text ends
  // the turn); not working, it rests as the bare avatar.
  const look = { shape: "hexagone", face: "neutre", color: "#FF3B30", state: "working", pose: "" };
  const card = () => page.evaluate(() => {
    const a = document.querySelector(".live-area");
    return a ? { rest: a.classList.contains("rest"), text: a.querySelector(".live-pane").textContent.trim() } : null;
  });
  await page.evaluate((look) => {
    window.SwarmChat.receive({ type: "setSession", sessionId: "after-text", state: "working", working: true, hasOlder: false, look,
      items: [{ id: "u1", ord: 1, kind: "user", ts: Date.now() / 1000 - 60, text: "go" },
              { id: "a1", ord: 2, kind: "agent", ts: Date.now() / 1000 - 30, text: "正在把新文件写入 FMG，校验完后发到群里。" }] });
  }, look);
  await page.waitForTimeout(300);
  const early = await card();
  await page.waitForTimeout(3200);
  const later = await card();
  assert(early && early.rest && later && !later.rest && later.text.includes("Working"), `Working after text shows Working: ${JSON.stringify({ early, later })}`);
  await page.evaluate((look) => {
    window.SwarmChat.receive({ type: "patch", sessionId: "after-text", state: "idle", working: false, look: Object.assign({}, look, { state: "waiting" }) });
  }, look);
  await page.waitForTimeout(400);
  const ended = await card();
  assert(ended && ended.rest, `Turn ended: the card rests: ${JSON.stringify(ended)}`);
  await page.context().close();
  console.log("agent state test: PASSED");
}

// Live avatar eyes (32 px, k = 1.2) stay continuous across state transitions and never get stomped
// or thrashed by colliding archived/stopped workers or hollow subagents.
async function runBloubMotionTest(browser, baseUrl) {
  const page = await webkitPage(browser, { viewport: { width: 1100, height: 900 } });
  await page.goto(`${baseUrl}/index.html?demo=none&platform=mac`, { waitUntil: "networkidle" });
  const eyeCheck = await page.evaluate(async () => {
    const origNow = Date.now;
    let fakeNow = origNow();
    Date.now = () => fakeNow;
    try {
      const waitTick = () => new Promise((r) => setTimeout(() => requestAnimationFrame(r), 45));
      const centersFromHtml = (html) => {
        const div = document.createElement("div");
        div.innerHTML = html;
        const eyes = [...div.querySelectorAll("path.bloub-eye")];
        if (eyes.length !== 2) return null;
        return eyes.map((p) => {
          const nums = (p.getAttribute("d") || "").match(/-?[\d.]+/g).map(Number);
          let sx = 0, sy = 0, n = nums.length / 2;
          for (let i = 0; i < nums.length; i += 2) { sx += nums[i]; sy += nums[i + 1]; }
          return [sx / n, sy / n];
        });
      };
      const fill = () => {
        const bg = document.querySelector(".live-avatar svg.bloub path.bloub-bg");
        return bg ? bg.getAttribute("fill") : null;
      };
      const galet = { shape: "galet", face: "attentif", color: "#B8309A", state: "waiting", pose: "watching" };
      window.SwarmChat.receive({
        type: "setSession", sessionId: "eye-cont", state: "idle", working: false, hasOlder: false, look: galet,
        members: [
          Object.assign({ id: "live-m", name: "turn-source", label: "回合来源" }, galet),
          { id: "arch-m", name: "old-worker", label: "旧任务", shape: "galet", face: "attentif", color: "#B8309A", state: "stopped", pose: "" },
          { id: "sub-m", name: "sub", label: "Sub", shape: "galet", face: "attentif", color: "#B8309A", hollow: true, state: "working", pose: "" },
        ],
        items: [{ id: "u1", ord: 1, kind: "user", ts: fakeNow / 1000 - 10, text: "hi" }],
      });
      await waitTick();
      const fillAfterInit = fill();
      // Sample right before and 1 ms after each state transition across several timestamps
      // (covering left/right watching slots and working turns) to catch any scale-mismatch jump.
      let maxJump = 0;
      const measureTransition = (msg) => {
        const before = centersFromHtml(window.Bloub.svg(galet, 32, { badge: false }));
        window.SwarmChat.receive(msg);
        fakeNow += 1;
        const after = centersFromHtml(window.Bloub.svg(galet, 32, { badge: false }));
        if (before && after) {
          const j = Math.max(
            Math.hypot(after[0][0] - before[0][0], after[0][1] - before[0][1]),
            Math.hypot(after[1][0] - before[1][0], after[1][1] - before[1][1])
          );
          if (j > maxJump) maxJump = j;
        }
      };
      for (let i = 0; i < 6; i++) {
        fakeNow += 1450;
        measureTransition({
          type: "patch", sessionId: "eye-cont", state: "working", working: true,
          look: Object.assign({}, galet, { state: "working", pose: "" }),
          members: [
            { id: "arch-m", name: "old-worker", label: "旧任务", shape: "galet", face: "attentif", color: "#B8309A", state: "stopped", pose: "" },
            { id: "live-m", name: "turn-source", label: "回合来源", shape: "galet", face: "attentif", color: "#B8309A", state: "working", pose: "" },
            { id: "sub-m", name: "sub", label: "Sub", shape: "galet", face: "attentif", color: "#B8309A", hollow: true, state: "waiting", pose: "" },
          ],
        });
        fakeNow += 1300;
        measureTransition({
          type: "patch", sessionId: "eye-cont", state: "idle", working: false,
          look: Object.assign({}, galet, { state: "waiting", pose: "watching" }),
        });
      }
      await waitTick();
      const fillWhileWatching = fill();
      measureTransition({
        type: "patch", sessionId: "eye-cont", state: "idle", working: false,
        look: Object.assign({}, galet, { state: "waiting", pose: "" }),
      });
      await waitTick();
      const fillAfterEnd = fill();
      return { fillAfterInit, fillWhileWatching, fillAfterEnd, maxJump };
    } finally {
      Date.now = origNow;
    }
  });
  assert(eyeCheck.fillAfterInit === "#B8309A" && eyeCheck.fillWhileWatching === "#B8309A" && eyeCheck.fillAfterEnd === "#B8309A",
    `Archived/hollow collider never turns live avatar stopped: ${JSON.stringify(eyeCheck)}`);
  assert(eyeCheck.maxJump < 2.5, `Live avatar eyes stay continuous across state transitions: ${JSON.stringify(eyeCheck)}`);
  await page.context().close();
  console.log("bloub motion test: PASSED", JSON.stringify(eyeCheck));
}

// the user never knows an agent's id: every place names it by its label, and @ in the composer
// completes, shows and resolves names (the id goes out underneath).
async function runAgentNameTest(browser, baseUrl) {
  const page = await webkitPage(browser, { viewport: { width: 1100, height: 900 } });
  await page.addInitScript(() => {
    window.__nativePosts = [];
    window.webkit = { messageHandlers: { swarm: { postMessage(m) { window.__nativePosts.push(m); } } } };
    // The app's @ answer (Mentions.swift): this swarm's members by name.
    window.SwarmDemoComplete = (path) => {
      if (!path.startsWith("/v1/complete/agents")) return null;
      const q = decodeURIComponent((/[?&]q=([^&]*)/.exec(path) || [])[1] || "");
      const all = [
        { name: "dx-km-watch", label: "盯学城更新", session: "conv-dx", shape: "hexagone", face: "neutre", color: "#34C759" },
        { name: "notes-curator", label: "整理笔记", session: "conv-notes", shape: "goutte", face: "neutre", color: "#FF9500" },
      ];
      return { items: all.filter((it) => it.label.startsWith(q) || it.name.startsWith(q)) };
    };
  });
  await page.goto(`${baseUrl}/index.html?demo=none&platform=mac`, { waitUntil: "networkidle" });
  const members = [
    { name: "notes-curator", label: "整理笔记", conversation: "conv-notes", shape: "goutte", face: "neutre", color: "#FF9500", state: "waiting", pose: "" },
    { name: "dx-km-watch", label: "盯学城更新", conversation: "conv-dx", shape: "hexagone", face: "neutre", color: "#34C759", state: "working", pose: "" },
  ];
  await page.evaluate((members) => {
    window.SwarmChat.receive({ type: "setSession", sessionId: "coord", state: "idle", hasOlder: false, members,
      items: [
        { id: "u1", ord: 1, kind: "user", ts: 1763700000, text: "@notes-curator 先停一下" },
        { id: "a1", ord: 2, kind: "agent", ts: 1763700010, text: "已经让 @notes-curator 停下，@dx-km-watch 继续盯。" },
      ] });
  }, members);
  await page.waitForTimeout(250);
  const shown = await page.evaluate(() => ({
    user: [...document.querySelectorAll(".mention-chip")].map((e) => e.textContent),
    agent: [...document.querySelectorAll(".member-ref .member-ref-name")].map((e) => e.textContent),
    text: document.querySelector("[data-slot='blocks']").textContent,
  }));
  assert(shown.user.includes("@整理笔记"), `your own @id reads as the name: ${JSON.stringify(shown.user)}`);
  assert(shown.agent.includes("整理笔记") && shown.agent.includes("盯学城更新"), `an agent's @id shows the name: ${JSON.stringify(shown.agent)}`);
  assert(!/notes-curator|dx-km-watch/.test(shown.text), `no id left in the transcript: ${shown.text}`);

  await page.click(".composer-input");
  await page.keyboard.type("@盯学");
  await page.waitForTimeout(250);
  const items = await page.evaluate(() => [...document.querySelectorAll(".complete-item")].map((e) => ({
    title: e.querySelector(".complete-title").textContent, icon: Boolean(e.querySelector(".complete-icon svg")) })));
  assert(items.length && items[0].title === "盯学城更新" && items[0].icon, `@ completes by name, with the avatar: ${JSON.stringify(items)}`);
  await page.keyboard.press("Enter");
  await page.keyboard.type("看一下");
  await page.waitForTimeout(100);
  const draft = await page.evaluate(() => document.querySelector(".composer-input").textContent);
  assert(draft.startsWith("@盯学城更新 "), `the draft shows the name: ${JSON.stringify(draft)}`);
  await page.click(".send-btn");
  await page.waitForTimeout(150);
  const send = await page.evaluate(() => (window.__swarmSent || window.__nativePosts || []).filter((m) => m.action === "send").pop());
  assert(send && send.targetId === "conv-dx" && send.text === "看一下", `the name goes out as the member: ${JSON.stringify(send)}`);

  await page.keyboard.type("问问 @整理笔记 进度");
  await page.click(".send-btn");
  await page.waitForTimeout(150);
  const mid = await page.evaluate(() => (window.__swarmSent || window.__nativePosts || []).filter((m) => m.action === "send").pop());
  assert(mid && mid.text === "问问 @notes-curator 进度" && !mid.targetId, `a name mid-text goes out as its id: ${JSON.stringify(mid)}`);
  await page.context().close();
  console.log("agent name test: PASSED");
}

// One agent, one mark (DESIGN.md "Agent marks"): the page never makes a mark. The @ menu, @id and
// conversation links, and board chips all draw the shape, face and color the app sent, for members of
// this swarm and for agents of other groups alike (the user, build 331: the @ menu drew its own marks).
async function runAgentMarkTest(browser, baseUrl) {
  const page = await webkitPage(browser, { viewport: { width: 1100, height: 900 } });
  // The app's board table, as AppModel.look(of:) gives it: every answer the page gets comes from it.
  const board = [
    { name: "kuvub", label: "MCP 说明", session: "conv-kuvub", shape: "capsule", face: "attentif", color: "#0099D4" },
    { name: "monitor-skill", label: "监控技能设计", session: "conv-mon", shape: "triangle", face: "attentif", color: "#FAB800" },
    { name: "work", label: "work", session: "conv-mt", shape: "cercle", face: "attentif", color: "#2BA159" },
  ];
  await page.addInitScript((board) => {
    window.webkit = { messageHandlers: { swarm: { postMessage() {} } } };
    window.SwarmDemoComplete = (path) => {
      if (path.startsWith("/v1/agent-labels")) {
        const looks = {};
        for (const a of board) looks[a.name] = looks[a.session] = { shape: a.shape, face: a.face, color: a.color, name: a.name, label: a.label, conversation: a.session };
        return { labels: Object.fromEntries(board.map((a) => [a.name, a.label])), looks };
      }
      if (path.startsWith("/v1/complete/agents")) return { items: board.map((a) => Object.assign({ detail: "" }, a)) };
      return null;
    };
  }, board);
  await page.goto(`${baseUrl}/index.html?demo=none&platform=mac`, { waitUntil: "networkidle" });
  const kuvub = board[0];
  await page.evaluate((k) => {
    window.SwarmChat.receive({ type: "setSession", sessionId: "conv-lead", state: "idle", hasOlder: false,
      members: [{ name: k.name, label: k.label, conversation: k.session, shape: k.shape, face: k.face, color: k.color, state: "waiting", pose: "" }],
      items: [{ id: "a1", ord: 1, kind: "agent", ts: 1763700000,
        text: "@kuvub 写完了，@monitor-skill 在等审阅，[work](conversation://conv-mt) 继续跑，`kuvub` 已合并。" }] });
  }, kuvub);
  await page.waitForTimeout(300);
  await page.click(".composer-input");
  await page.keyboard.type("@");
  await page.waitForTimeout(300);
  const seen = await page.evaluate(() => {
    const out = [];
    for (const el of document.querySelectorAll(".member-ref, .board-who, .complete-item")) {
      const name = (el.querySelector(".member-ref-name, .complete-title") || el).textContent.trim();
      const svg = el.querySelector("svg.bloub");
      out.push({ where: el.className.split(" ")[0], name, key: svg ? svg.dataset.bk || "disc" : "none" });
    }
    return out;
  });
  for (const a of board) {
    const want = `${a.shape}/${a.face}/${a.color}`;
    const marks = seen.filter((m) => m.name === a.label);
    assert(marks.some((m) => m.where === "complete-item") && marks.some((m) => m.where === "member-ref"),
      `${a.label} shows in the @ menu and in the message: ${JSON.stringify(seen)}`);
    assert(marks.every((m) => m.key === want), `${a.label} has one mark everywhere (${want}): ${JSON.stringify(marks)}`);
  }
  await page.context().close();
  console.log("agent mark test: PASSED");
}

// Agent ids in text (DESIGN.md "Agent marks"): an agent's @id never shows raw. A member of the open
// group, an agent of another group and a deleted one in a reply, a board tool's row and the board pane;
// a chip never breaks between its mark and its name; inline code stays literal.
// A turn the user did not start opens with its source line: the waking agent's chip (a tap opens the
// post), an alarm or terminal glyph for its own wake-ups, a failed worker's chip; the time at its end
// and no centred time line for that turn. the user's own turns get none.
async function runTurnSourceTest(browser, baseUrl) {
  const page = await webkitPage(browser, { viewport: { width: 393, height: 852 } });
  await page.goto(`${baseUrl}/index.html?demo=none&platform=ios`, { waitUntil: "networkidle" });
  const now = new Date();
  const y0 = Math.floor(new Date(now.getFullYear(), now.getMonth(), now.getDate() - 1, 23, 0, 0).getTime() / 1000);
  const t0 = Math.floor(new Date(now.getFullYear(), now.getMonth(), now.getDate(), 8, 0, 0).getTime() / 1000);
  const members = [{ name: "digest", conversation: "c-d", shape: "galet", face: "heureux", color: "#34C759", state: "waiting" },
    { name: "uploader", conversation: "c-u", shape: "hexagone", face: "attentif", color: "#AF52DE", state: "waiting" }];
  await page.evaluate(({ y0, t0, members }) => {
    window.SwarmChat.receive({ type: "setSession", sessionId: "src", state: "idle", hasOlder: false, members, items: [
      { id: "b0", ord: 0, kind: "inbox", brief: true, sender: "digest", seq: 1, ts: y0, text: "the brief" },
      { id: "u1", ord: 1, kind: "user", ts: y0 + 60, text: "go" },
      { id: "a1", ord: 2, kind: "agent", ts: y0 + 65, text: "ok" },
      // Crosses midnight into Today: centered "Today" heading, source line keeps HH:MM only.
      { id: "i1", ord: 3, kind: "inbox", sender: "digest", seq: 4, postTitle: "模板好了", ts: t0, text: "body" },
      { id: "i1p1", ord: 3, kind: "inbox", sender: "uploader", seq: 5, ts: t0, text: "also" },
      // Agent worked 7 min after source line before first reply: no duplicate bare time line under source.
      { id: "a2", ord: 4, kind: "agent", ts: t0 + 420, text: "read them" },
      // Second agent reply 8 min later in same turn: gets left-aligned bare time line.
      { id: "a2b", ord: 5, kind: "agent", ts: t0 + 900, text: "follow up" },
      // the user message 10 min later: gets right-aligned .user-time, no centered timestamp.
      { id: "u2", ord: 6, kind: "user", ts: t0 + 1500, text: "status?" },
      { id: "a2c", ord: 7, kind: "agent", ts: t0 + 1505, text: "all green" },
      { id: "i2", ord: 8, kind: "inbox", sender: "lead", source: "wake", seq: 6, ts: t0 + 3600, text: "check" },
      { id: "a3", ord: 9, kind: "agent", ts: t0 + 3605, text: "checked" },
      { id: "i3", ord: 10, kind: "inbox", sender: "agentix", seq: 7, ts: t0 + 4000, text: "uploader's turn failed" },
      { id: "a4", ord: 11, kind: "agent", ts: t0 + 4010, text: "retrying" },
      { id: "w1", ord: 12, kind: "wake", source: "task", text: "", ts: t0 + 5000 },
      { id: "a5", ord: 13, kind: "agent", ts: t0 + 5005, text: "done" },
      { id: "i4", ord: 14, kind: "inbox", sender: "agentix", seq: 8, ts: t0 + 6000, text: "App bug" },
      { id: "a6", ord: 15, kind: "agent", ts: t0 + 6005, text: "triaged" },
      { id: "i5", ord: 16, kind: "inbox", sender: "agentix", seq: 9, ts: t0 + 7000, text: "notice" },
      { id: "a7", ord: 17, kind: "agent", ts: t0 + 7005, text: "noted" },
      { id: "i6", ord: 18, kind: "inbox", sender: "ghost", seq: 10, ts: t0 + 8000, text: "who" },
      { id: "a8", ord: 19, kind: "agent", ts: t0 + 8005, text: "answered" },
    ] });
  }, { y0, t0, members });
  await page.waitForTimeout(500);
  const got = await page.evaluate(() => ({
    lines: [...document.querySelectorAll(".turn-source")].map((el) => ({
      who: [...el.querySelectorAll(".turn-source-who, .turn-source-system")].map((w) => w.textContent),
      glyph: [...el.querySelectorAll(".turn-source-glyph")].map((g) => g.querySelector(".turn-source-mark") ? "agentix" : g.textContent),
      dot: el.querySelectorAll(".member-ref.unknown").length,
      time: el.querySelector(".turn-source-time").textContent,
      bare: el.classList.contains("turn-time"),
      oneLine: el.getBoundingClientRect().height < 30,
    })),
    seps: [...document.querySelectorAll(".time-sep")].map((el) => el.textContent),
    userTimes: [...document.querySelectorAll(".block-user")].map((el) => el.querySelector(".user-time")?.textContent || ""),
    brief: [...document.querySelectorAll(".block-user")].map((el) => ({
      who: el.querySelector(".user-from .member-ref")?.textContent || "",
      time: el.querySelector(".user-from .turn-source-time")?.textContent || "",
      text: el.querySelector(".user-text")?.textContent || "",
    })),
    fontMatch: getComputedStyle(document.querySelector(".user-from")).fontSize === getComputedStyle(document.querySelector(".user-time")).fontSize &&
      getComputedStyle(document.querySelector(".user-from")).fontSize === getComputedStyle(document.querySelector(".turn-source")).fontSize,
    bodiesAfter: [...document.querySelectorAll(".turn-source")].map((el) => {
      if (el.classList.contains("turn-time")) return el.nextElementSibling?.textContent.trim();
      return el.closest("[data-block-id]").nextElementSibling?.textContent.trim();
    }),
  }));
  assert(got.lines.length === 8, `seven source lines plus one bare time line, got ${JSON.stringify(got.lines)}`);
  assert(JSON.stringify(got.lines.map((l) => l.who)) === JSON.stringify([["digest", "uploader"], [], [], ["System"], [], ["System"], ["System"], []]), `source agents ${JSON.stringify(got.lines)}`);
  assert(JSON.stringify(got.lines.map((l) => l.glyph)) === JSON.stringify([[], [], ["alarm"], ["agentix"], ["terminal"], ["agentix"], ["agentix"], []]), `source glyphs ${JSON.stringify(got.lines)}`);
  assert(got.lines.every((l) => /^\d\d:\d\d$/.test(l.time) && l.oneLine), `clock-only times on one line ${JSON.stringify(got.lines)}`);
  assert(got.lines.every((l) => l.dot === 0), `no gray dot for a sender the app cannot name ${JSON.stringify(got.lines)}`);
  assert(JSON.stringify(got.seps) === JSON.stringify(["Yesterday", "Today"]), `centered headings are day boundaries only ${JSON.stringify(got.seps)}`);
  assert(got.userTimes[0] === "" && got.userTimes[1] === "" && /^\d\d:\d\d$/.test(got.userTimes[2]), `right-aligned user time only after 5m gap ${JSON.stringify(got.userTimes)}`);
  assert(got.brief[0].who === "digest" && /^\d\d:\d\d$/.test(got.brief[0].time) && got.brief[0].text === "the brief" &&
    got.brief[1].who === "" && got.brief[1].text === "go" && got.brief[2].who === "" && got.brief[2].text === "status?",
    `the brief is a bubble from its sender with clock time ${JSON.stringify(got.brief)}`);
  assert(got.fontMatch, "brief header shares font size with user-time and turn-source");
  assert(JSON.stringify(got.bodiesAfter) === JSON.stringify(["read them", "follow up", "checked", "retrying", "done", "triaged", "noted", "answered"]), `lines open their turns ${JSON.stringify(got.bodiesAfter)}`);
  await page.evaluate(() => { window.__swarmSent = []; });
  await page.click(".turn-source-who >> nth=0");
  const sent = await page.evaluate(() => (window.__swarmSent || []).map((m) => m.action === "openMember" ? `openMember:${m.sessionId}` : m.action));
  assert(sent.join() === "openMember:c-d", `tapping the chip opens that agent's conversation ${JSON.stringify(sent)}`);
  const glyphLinks = await page.evaluate(() => document.querySelectorAll(".turn-source-glyph [role], .turn-source-glyph[role]").length);
  assert(glyphLinks === 0, "a glyph source is not a link");
  await page.close();
  console.log("turn source line: ok");
}

async function runAgentIdTest(browser, baseUrl) {
  const page = await webkitPage(browser, { viewport: { width: 420, height: 900 } });
  const out = { name: "onpolicy-scale-1203", label: "On-policy 蒸馏扩量冲刺", session: "conv-onp", shape: "hexagone", face: "attentif", color: "#3b5bdb" };
  const mine = { name: "train-eval", label: "Swarm 停滞与异常看门狗", conversation: "conv-te", shape: "triangle", face: "neutre", color: "#e152b0" };
  await page.addInitScript((out) => {
    window.webkit = { messageHandlers: { swarm: { postMessage() {} } } };
    window.SwarmDemoComplete = (path) => {
      if (!path.startsWith("/v1/agent-labels")) return null;
      const row = { shape: out.shape, face: out.face, color: out.color, name: out.name, label: out.label, conversation: out.session };
      return { labels: { [out.name]: out.label }, looks: { [out.name]: row, [out.session]: row } };
    };
  }, out);
  await page.goto(`${baseUrl}/index.html?demo=none&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(200);
  const filler = "目前组内只保留在跑或常驻成员，如果这类常驻的你也想暂时收起来、";
  await page.evaluate(({ mine, filler }) => {
    window.SwarmChat.receive({ type: "setSession", sessionId: "conv-lead", state: "working", hasOlder: false, members: [Object.assign({ state: "waiting", pose: "" }, mine)],
      items: [
        { id: "a1", ord: 1, kind: "agent", ts: 1763700000,
          text: `${filler}@train-eval 和 @onpolicy-scale-1203 在跑，\`@train-eval\` 也是，\`@types/node\` 与 \`@gone-agent\` 原样，@gone-agent 不认识。` },
        { id: "u2", ord: 2, kind: "user", text: "看看" },
        { id: "t3", ord: 3, kind: "tool", tool: { name: "read_conversation", status: "done", icon: "forum", act: ["Read conversation", "Read conversation"], detail: "`@onpolicy-scale-1203`" } },
        { id: "t4", ord: 4, kind: "tool", tool: { name: "post_message", status: "running", icon: "send", act: ["Post to @gone-agent", "Post to @gone-agent"], detail: "done" } },
      ] });
  }, { mine, filler });
  await page.waitForTimeout(500);
  const got = await page.evaluate(() => {
    const chip = (el) => {
      const svg = el.querySelector("svg.bloub");
      const icon = el.querySelector(".member-ref-icon").getBoundingClientRect();
      const name = el.querySelector(".member-ref-name").getBoundingClientRect();
      return { name: el.querySelector(".member-ref-name").textContent, key: svg ? svg.dataset.bk || "disc" : "none",
        unknown: el.classList.contains("unknown"), oneLine: Math.abs(icon.top + icon.height / 2 - (name.top + name.height / 2)) < 6 };
    };
    const body = document.querySelector('[data-block-id="a1"]') || document.querySelector(".agent-body");
    return {
      text: [...body.querySelectorAll(".member-ref")].map(chip),
      code: [...body.querySelectorAll("code")].map((c) => c.textContent),
      raw: /@(train-eval|onpolicy-scale-1203)/.test(body.textContent),
      tools: [...document.querySelectorAll(".live-area .member-ref")].map(chip),
      toolText: [...document.querySelectorAll(".live-area .live-row")].map((r) => r.textContent),
    };
  });
  const want = `${out.shape}/${out.face}/${out.color}`;
  const byName = (list, n) => list.find((c) => c.name === n);
  assert(byName(got.text, mine.label) && byName(got.text, mine.label).key === `${mine.shape}/${mine.face}/${mine.color}`, `the group's member is its chip: ${JSON.stringify(got.text)}`);
  assert(byName(got.text, out.label) && byName(got.text, out.label).key === want, `another group's agent has its own mark (${want}): ${JSON.stringify(got.text)}`);
  assert(!got.raw, "no known @id shows raw in a reply");
  assert(got.text.filter((c) => c.name === mine.label).length === 2, `a known @id alone in inline code is its chip: ${JSON.stringify(got.text)}`);
  assert(JSON.stringify(got.code) === JSON.stringify(["@types/node", "@gone-agent"]), `other inline code stays literal: ${JSON.stringify(got.code)}`);
  assert(!byName(got.text, "gone-agent"), `an unknown @word in a reply stays text: ${JSON.stringify(got.text)}`);
  assert(got.text.every((c) => c.oneLine), `no chip breaks between its mark and name: ${JSON.stringify(got.text)}`);
  assert(byName(got.tools, out.label) && byName(got.tools, out.label).key === want, `a board tool's target is its chip: ${JSON.stringify(got.tools)} ${JSON.stringify(got.toolText)}`);
  const gone = byName(got.tools, "gone-agent");
  assert(gone && gone.unknown && gone.key === "disc", `a deleted agent in a tool row is a gray mark and its id: ${JSON.stringify(got.tools)}`);
  assert(got.toolText.every((t) => !/@(onpolicy|gone)|`/.test(t)), `no raw @id (or its backticks) in a tool row: ${JSON.stringify(got.toolText)}`);
  // The chip that wrapped in the user's screenshot: at every width, mark and name stay on one line.
  for (let w = 300; w <= 420; w += 7) {
    await page.setViewportSize({ width: w, height: 900 });
    await page.waitForTimeout(30);
    const broken = await page.evaluate(() => [...document.querySelectorAll(".agent-body .member-ref")].some((el) => el.getClientRects().length > 1));
    assert(!broken, `a chip broke across lines at width ${w}`);
  }
  await page.context().close();
  console.log("agent id test: PASSED");
}

// Focus survives the page switching from Home to a chat: the app sends `focus` while Home is showing and
// the chat's bootstrap right after (opening a chat from the sidebar or the command center).
async function runFocusSwitchTest(browser, baseUrl) {
  const page = await webkitPage(browser, { viewport: { width: 1100, height: 900 } });
  await page.goto(`${baseUrl}/index.html?demo=home&platform=mac`, { waitUntil: "networkidle" });
  await page.waitForTimeout(300);
  const A = JSON.parse(fs.readFileSync(path.join(webRoot, "demo", "chat.json"), "utf8"));
  const B = JSON.parse(fs.readFileSync(path.join(webRoot, "demo", "work.json"), "utf8"));
  const active = () => page.evaluate(() => {
    const a = document.activeElement;
    return a ? `${a.tagName}.${a.className}` : "none";
  });
  const run = async (label, before, after) => {
    await page.evaluate(before);
    await page.waitForTimeout(400);
    const got = await active();
    console.log(`focus switch ${label}: ${got}`);
    return got.includes("composer-input");
  };
  const results = [];
  results.push(["home focus, then chat", await run("home focus, then chat",
    () => window.SwarmChat.receive({ type: "command", name: "focus" }), null)]);
  results.push(["chat bootstrap after focus", await run("chat bootstrap after focus",
    (A) => window.SwarmChat.receive(A), null)]);
  await page.evaluate((A) => { window.SwarmChat.receive({ type: "command", name: "focus" }); window.SwarmChat.receive(A); }, B);
  await page.waitForTimeout(400);
  const sw = await active();
  console.log(`focus switch chat to chat: ${sw}`);
  results.push(["chat to chat", sw.includes("composer-input")]);
  const bad = results.filter(([, ok]) => !ok).map(([l]) => l);
  assert(bad.length === 0, `focus lost on: ${bad.join(", ")}`);
  console.log("focus switch test: PASSED");
}

async function runChatSwitchTest(browser, baseUrl) {
  const page = await webkitPage(browser, { viewport: { width: 1100, height: 900 } });
  await page.goto(`${baseUrl}/index.html?demo=none&platform=mac`, { waitUntil: "networkidle" });
  const demo = (n) => JSON.parse(fs.readFileSync(path.join(webRoot, "demo", `${n}.json`), "utf8"));
  const A = demo("chat");
  const B = demo("work");
  B.state = "idle";
  for (const it of B.items) delete it.live;
  B.items = B.items.concat(A.items.map((it) => Object.assign({}, it, { id: `x${it.id}`, ord: 500 + it.ord })));
  await page.evaluate((m) => window.SwarmChat.receive(m), A);
  await page.waitForTimeout(600);
  const frames = await page.evaluate(async (B) => {
    const out = [];
    let on = true;
    const end = () => Math.round(document.querySelector("[data-slot='blocks']").getBoundingClientRect().bottom - innerHeight);
    const tick = () => {
      out.push({ end: end(), hidden: document.getElementById("root").classList.contains("arriving") });
      if (on) requestAnimationFrame(tick);
    };
    window.SwarmChat.receive(B);
    window.SwarmChat.receive(B);
    requestAnimationFrame(tick);
    setTimeout(() => {
      const last = [...document.querySelectorAll("[data-slot='blocks'] > div:not(.meta-host)")].pop();
      const img = document.createElement("div");
      img.style.height = "240px";
      last.appendChild(img);
    }, 200);
    await new Promise((r) => setTimeout(r, 900));
    on = false;
    return out;
  }, B);
  const shown = frames.filter((f) => !f.hidden);
  const hiddenFrames = frames.length - shown.length;
  const base = shown[0].end;
  const off = shown.filter((f) => Math.abs(f.end - base) > 2).length;
  assert(hiddenFrames <= 20, `chat switch: transcript hidden for ${hiddenFrames} frames`);
  assert(off === 0, `chat switch: the end of the chat left the bottom in ${off} frames (a visible scroll)`);

  // A cached transcript being refetched (`refreshing`) stays hidden until the fetched one arrives,
  // so the switch never shows the cached text first.
  await page.evaluate((A) => window.SwarmChat.receive(A), A);
  await page.waitForTimeout(600);
  const fresh = await page.evaluate(async (B) => {
    const hidden = () => document.getElementById("root").classList.contains("arriving");
    const stale = Object.assign({}, B, { refreshing: true, items: B.items.slice(0, -3) });
    window.SwarmChat.receive(stale);
    await new Promise((r) => setTimeout(r, 150));
    const whileStale = hidden();
    window.SwarmChat.receive(Object.assign({}, B, { refreshing: false }));
    await new Promise((r) => setTimeout(r, 200));
    const afterFresh = hidden();
    window.SwarmChat.receive(Object.assign({}, B, { sessionId: "other", refreshing: true }));
    await new Promise((r) => setTimeout(r, 700));
    return { whileStale, afterFresh, capped: hidden() };
  }, B);
  assert(fresh.whileStale, "chat switch: a refreshing transcript showed before the fetched one");
  assert(!fresh.afterFresh, "chat switch: the fetched transcript stayed hidden");
  assert(!fresh.capped, "chat switch: a refresh that never lands kept the transcript hidden past 500 ms");
  await page.close();
  console.log(`chat switch test: PASSED (hidden ${hiddenFrames} frames)`);
}

async function runBoardTest(browser, baseUrl) {
  const page = await browser.newPage({ viewport: { width: 393, height: 852 }, colorScheme: "light" });
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(400);
  // Messages between agents are hidden by default, like tool steps; Settings > Display shows them.
  const hidden = await page.evaluate(() => document.querySelectorAll(".bpanel").length);
  assert(hidden === 0, `agent messages are hidden by default: ${hidden} panels`);
  await page.evaluate(() => window.SwarmChat.receive({ type: "display", display: { showAgentMessages: 1 } }));
  await page.waitForTimeout(200);
  const r = await page.evaluate(() => {
    // Board runs only: a message delivered to the agent is its own inbox card.
    const rows = [...document.querySelectorAll(".bpanel:not(.inbox-card) .msg-row:not(.bpanel-event)")];
    return {
      dirs: rows.map((row) => [...row.classList].find((c) => c.startsWith("dir-"))),
      names: [...document.querySelectorAll(".bpanel .board-who")].map((w) => w.textContent.trim()),
      untappable: rows.filter((row) => !row.dataset.openBoardMsg).length,
      eventTaps: document.querySelectorAll(".bpanel-event[data-open-board-msg]").length,
      panelTaps: document.querySelectorAll(".bpanel[data-open-board], .bpanel[role=button]").length,
      old: document.querySelectorAll(".bcard, .board-meta").length,
    };
  });
  const spawns = r.dirs.filter((d) => d === "dir-spawn").length;
  assert(spawns === 1, `a failed add and its retry must show one spawn, not ${spawns}`);
  assert(r.names.some((n) => n.includes("ui-researcher")), "the spawned worker is named in its row");
  // Sent messages are content and stay; received ones are a tool step like any other, so a finished
  // turn shows only what was sent.
  assert(!r.dirs.includes("dir-in") && r.dirs.includes("dir-out"), `only sent posts show once the turn is over: ${r.dirs}`);
  assert(r.untappable === 0 && r.eventTaps === 0 && r.panelTaps === 0,
    `each message row opens on its own, the panel and its event rows do not: ${JSON.stringify(r)}`);
  assert(r.old === 0, "no old board cards remain");

  // A row shows the first line and "…" in place of its closing punctuation when more follows; a tap on the row sends that one
  // message, whole, to the native pane, and a member's name opens that member instead.
  const row = page.locator(".bpanel .msg-row[data-open-board-msg]", { has: page.locator(".bpanel-line", { hasText: "…" }) })
    .filter({ has: page.locator(".board-who[role=link]") }).first();
  const line = await row.locator(".bpanel-line").textContent();
  assert(line.endsWith("ChatWebHost.swift…"), `a cut message is its first line, its full stop turned into an ellipsis: ${line}`);
  await page.evaluate(() => { window.__swarmSent = []; });
  await row.locator(".board-who[role=link]").first().click();
  await page.waitForTimeout(50);
  // Only what the tap sent: the page's own `arrived` may land after the reset on a slow machine.
  const tapSent = () => page.evaluate(() => window.__swarmSent.filter((m) => m.action !== "arrived"));
  let sent = (await tapSent()).map((m) => m.action);
  assert(sent.join() === "openMember", `Tapping a name opens that member only: ${sent}`);
  await page.evaluate(() => { window.__swarmSent = []; });
  await row.locator(".bpanel-line").click();
  await page.waitForTimeout(50);
  sent = await tapSent();
  const msg = sent.length === 1 && sent[0].action === "openBoardMessage" ? sent[0].message : null;
  assert(msg && typeof msg.text === "string" && msg.text.length > line.length - 1 && Array.isArray(msg.who) && msg.who.length > 0 &&
    ["in", "out", "spawn"].includes(msg.dir) && typeof msg.seq === "number" && typeof msg.ts === "number",
    `Tapping a row opens that one message in full: ${JSON.stringify(sent).slice(0, 300)}`);
  assert(await page.locator(".bpanel.open, .bpanel .open").count() === 0, "a tap never expands the transcript");

  // On a touch screen the agent's text is selectable like any text; a selection in it tells Swift
  // the turn's actions for the system edit menu (Copy Message, View Markdown, its steps), and a pick
  // comes back as menuPick "selection". No line under the answer.
  const lp = await page.evaluate(async () => {
    window.__swarmSent = [];
    const bodies = [...document.querySelectorAll(".agent-body")];
    const el = bodies[bodies.length - 1];
    const selectable = getComputedStyle(el).webkitUserSelect !== "none";
    const ps = el.querySelectorAll("p");
    const p = ps[ps.length - 1] || el;
    window.dispatchEvent(new Event("wheel"));
    p.scrollIntoView({ block: "center" });
    await new Promise((res) => setTimeout(res, 100));
    const range = document.createRange();
    range.selectNodeContents(p);
    const sel = window.getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
    await new Promise((res) => setTimeout(res, 120));
    const state = [...window.__swarmSent].reverse().find((m) => m.action === "selectionState") || {};
    const labels = (state.actions || []).map((a) => a.title);
    window.SwarmChat.receive({ type: "command", name: "menuPick", payload: { menu: "selection", id: "view-md" } });
    const line = document.querySelector(".meta-host .turn-meta");
    sel.removeAllRanges();
    return { selectable, canReply: state.canReply, labels, sent: window.__swarmSent.map((m) => m.action), md: (window.__swarmSent.find((m) => m.action === "showMarkdown") || {}).text || "",
      menuHidden: document.getElementById("msg-context-menu").hidden,
      lineShown: Boolean(line && getComputedStyle(line).display !== "none") };
  });
  assert(lp.selectable && lp.canReply && lp.labels.includes("View Markdown") && lp.labels.includes("Copy Message") && lp.labels.some((l) => /step/.test(l)) &&
    lp.sent.includes("showMarkdown") && lp.md.includes("WebKit") && lp.menuHidden,
    `selecting the agent's text puts the turn's actions in the edit menu and View Markdown sends the Markdown: ${JSON.stringify(lp).slice(0, 400)}`);
  assert(!lp.lineShown, "on a touch screen the line under the answer shows nothing");

  // Only what the user typed is a blue bubble. Every agent's message, its coordinator's too, is the
  // same received row and follows Show Agent Messages (2026-11-30: an agent's post was drawn as his
  // message, then a coordinator's ignored the setting). The text is the post from that report.
  const fromLead = await page.evaluate(async () => {
    const show = (on) => window.SwarmChat.receive({ type: "display", display: { showAgentMessages: on ? 1 : 0 } });
    const count = () => ({
      bubbles: [...document.querySelectorAll(".block-user")].map((e) => e.textContent.trim()),
      rows: document.querySelectorAll(".bpanel.inbox-card").length,
    });
    show(false);
    window.SwarmChat.receive({
      type: "setSession", sessionId: "worker-lead", title: "On Policy 自检", state: "idle", working: false, isWorker: true,
      members: [{ name: "coordinator", conversation: "conv-lead", state: "idle" }],
      items: [
        { id: "u1", ord: 1, kind: "user", ts: 1796024000, text: "2ep 如何" },
        { id: "s4784", ord: 2, kind: "inbox", ts: 1796024844, sender: "coordinator", seq: 1414,
          title: "急查：433601 (2ep) / 433602 (1ep) 哪个刚完赛及终盘分数",
          text: "@selfcheck-exp-design the user 刚看到有个评测任务完成了，问是不是 `2ep`（`433601`）。\n\n回帖 @work。" },
        { id: "s4785", ord: 3, kind: "inbox", ts: 1796024845, sender: "", text: "an input in a board format this build does not know" },
      ],
    });
    await new Promise((r) => setTimeout(r, 150));
    const hidden = count();
    show(true);
    await new Promise((r) => setTimeout(r, 150));
    const shown = count();
    return { hidden, shown };
  });
  assert(fromLead.hidden.bubbles.length === 1 && fromLead.hidden.bubbles[0].includes("2ep 如何") && fromLead.hidden.rows === 0 &&
    fromLead.shown.bubbles.length === 1 && fromLead.shown.rows === 2,
    `Only the user's own message is a bubble; every agent's message is a received row that follows Show Agent Messages: ${JSON.stringify(fromLead)}`);

  // A coordinator or a plain chat has a real user: a subagent reporting back (agy signs it
  // "<role> (<type>)"; the runner keeps the role, the member's name) is a received row, never the user's bubble, even from an older
  // swarmd.
  const report = await page.evaluate(() => {
    window.SwarmChat.receive({
      type: "setSession", sessionId: "coord-report", title: "Coordinator", state: "idle", working: false, isWorker: false,
      members: [{ name: "Infra DeepSeek Fixer", conversation: "conv-self", state: "idle" }],
      items: [
        { id: "u1", ord: 1, kind: "user", ts: 1795916000, text: "Fix it and reply to him." },
        { id: "i1", ord: 2, kind: "inbox", ts: 1795916858, sender: "Infra DeepSeek Fixer", text: "Fixed and verified.\n\nDetails follow." },
        { id: "i2", ord: 3, kind: "inbox", ts: 1795916900, sender: "Infra DeepSeek Fixer (self)", text: "Second report." },
      ],
    });
    return { bubbles: document.querySelectorAll(".block-user").length - 1, rows: document.querySelectorAll(".bpanel.inbox-card").length };
  });
  assert(report.bubbles === 0 && report.rows === 2, `A subagent's report in a coordinator chat is a received row: ${JSON.stringify(report)}`);

  // Spawns in a row share one panel with a hairline between them; a long run keeps the newest
  // five rows under an "N earlier" row; worker names still open the worker; no timestamps show.
  await page.evaluate(() => {
    const mkSpawn = (id, ord, ts, member) => ({
      id, ord, kind: "tool", ts,
      tool: { name: "swarm", verb: "Spawned", icon: "robot_2", member, status: "done", summary: `worker @${member}` },
    });
    window.SwarmChat.receive({
      type: "setSession",
      sessionId: "board-multi",
      title: "Multi spawn",
      state: "idle",
      working: false,
      members: [
        { name: "gws-builder", conversation: "conv-builder", state: "working" },
        { name: "gws-plugin-ops", conversation: "conv-ops", state: "working" },
        { name: "w3", conversation: "conv-w3", state: "working" },
        { name: "w4", conversation: "conv-w4", state: "working" },
        { name: "w5", conversation: "conv-w5", state: "working" },
        { name: "w6", conversation: "conv-w6", state: "working" },
      ],
      items: [
        mkSpawn("m1", 1, 1795425590, "gws-builder"),
        mkSpawn("m2", 2, 1795425600, "gws-plugin-ops"),
        { id: "m3", ord: 3, kind: "agent", ts: 1795425605, text: "Started both workers." },
        mkSpawn("m4", 4, 1795425610, "gws-builder"),
        mkSpawn("m5", 5, 1795425615, "gws-plugin-ops"),
        mkSpawn("m6", 6, 1795425620, "w3"),
        mkSpawn("m7", 7, 1795425625, "w4"),
        mkSpawn("m8", 8, 1795425630, "w5"),
        mkSpawn("m9", 9, 1795425635, "w6"),
      ],
    });
  });
  await page.waitForTimeout(200);
  const panels = await page.evaluate(() => [...document.querySelectorAll(".bpanel")].map((el) => ({
    rows: el.querySelectorAll(".msg-row[data-open-board-msg]").length,
    more: (el.querySelector(".bpanel-more") || {}).textContent || "",
    text: el.textContent,
  })));
  assert(panels.length === 2 && panels[0].rows === 2 && panels[1].rows === 5 && panels[1].more === "1 earlier",
    `spawns group into panels of at most five rows: ${JSON.stringify(panels.map((p) => [p.rows, p.more]))}`);
  assert(panels.every((p) => !/\b\d{2}:\d{2}\b/.test(p.text)), "board panels show no timestamps");
  await page.evaluate(() => { window.__swarmSent = []; });
  await page.locator(".bpanel").first().locator(".board-who", { hasText: "gws-plugin-ops" }).click();
  await page.waitForTimeout(50);
  const openedOps = (await tapSent()).map((m) => m.action + ":" + (m.sessionId || ""));
  assert(openedOps.join() === "openMember:conv-ops", `Tapping a worker name opens it: ${JSON.stringify(openedOps)}`);
  console.log(`board test: PASSED (${r.dirs.length} rows)`);
  await page.close();
}

// A whole turn as swarmd sends it (replayed from a probe run in the iPhone simulator): a prompt
// sent from a three-line composer, thinking, tool steps with text between them, the window of 80
// items moving on, and the turn ending, which folds its steps. WebKit has no scroll anchoring, so
// the page runs with `overflow-anchor: none` (Chromium would otherwise hide every jump). What is on
// screen must never move back (down) by more than a few pixels in a frame, in total, at the bottom
// or while reading further up.
async function runTurnTest(browser, baseUrl) {
  const page = await webkitPage(browser, { viewport: { width: 393, height: 852 }, colorScheme: "light" });
  const errors = [];
  page.on("pageerror", (e) => errors.push(`pageerror: ${e.message}`));
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
  await page.evaluate(() => { document.documentElement.style.setProperty("--safe-top", "116px"); document.documentElement.style.setProperty("--safe-bottom", "34px"); });
  await page.waitForTimeout(300);
  const run = (reading) => page.evaluate(async (reading) => {
    const wait = (ms) => new Promise((res) => setTimeout(res, ms));
    const send = (m) => window.SwarmChat.receive(Object.assign({ type: "patch", sessionId: "turn" }, m));
    const long = "A paragraph of agent text that wraps across several lines on an iPhone so the transcript has real height to it. ";
    const items = [];
    let ord = 1000;
    for (let i = 0; i < 80; i += 1) items.push({ id: `h${i}`, ord: ord++, kind: i % 2 ? "agent" : "user", text: i % 2 ? long + long : `Question ${i}` });
    window.SwarmChat.receive({ type: "setSession", sessionId: "turn", title: "Turn", state: "idle", working: false, items: items.slice(), look: { shape: "cercle", face: "attentif", color: "#5E6AD2", state: "waiting", pose: "" } });
    await wait(400);
    window.scrollTo(0, document.documentElement.scrollHeight);
    await wait(300);
    // The native scroll view, a frame behind on the page's height, sends back a stale position
    // (measured on opening a chat: 0). It is not the reader: the page goes straight back.
    window.scrollTo(0, 0);
    await wait(60);
    const bounced = document.documentElement.scrollHeight - window.innerHeight - window.scrollY;
    if (reading) {
      window.dispatchEvent(new Event("touchstart"));
      window.scrollTo(0, window.scrollY - 1500);
      await wait(30);
      window.dispatchEvent(new Event("touchend"));
      await wait(300);
    }

    // Every frame: how far each block that was on screen last frame moved on screen (+ is down).
    const steps = [];
    let prev = new Map();
    let on = true;
    let phase = "";
    const tick = () => {
      const now = new Map();
      for (const el of document.querySelectorAll("[data-slot='blocks'] > [data-block-id]")) {
        if (el.classList.contains("leaving") || el.classList.contains("kept")) continue;
        // The agent's card trails the conversation: it goes down with what comes in above it.
        if (el.dataset.blockId === "live") continue;
        const r = el.getBoundingClientRect();
        // A block still at no height (it grows in from nothing) is not on screen yet.
        if (r.height >= 1 && r.bottom > 116 && r.top < window.innerHeight - 120) now.set(el, r.top);
      }
      let worst = 0;
      for (const [el, top] of now) if (prev.has(el)) worst = Math.max(worst, top - prev.get(el));
      // The conversation never gets shorter: room given up stays until new content fills it.
      const h = document.documentElement.scrollHeight;
      if (lastH && h < lastH - 0.5) shrank.push({ phase, by: Math.round(lastH - h) });
      lastH = h;
      steps.push({ phase, back: worst });
      prev = now;
      if (on) requestAnimationFrame(frame);
    };
    // Measured once the frame's callbacks have all run (the page's scroll follower among them), so
    // what is measured is what gets painted, not a state between two callbacks of the same frame.
    const frame = () => setTimeout(tick, 0);
    requestAnimationFrame(frame);

    const dropFirst = () => [items.shift().id];
    const handoff = [];
    const shrank = [];
    let lastH = 0;
    const tool = (id, status, summary) => ({ id, ord: ord++, kind: "tool", tool: { name: "run_command", verb: "Ran", icon: "terminal", summary, status } });

    phase = "send";
    if (!reading) {
      const input = document.querySelector(".composer-input");
      input.focus();
      document.execCommand("insertText", false, "first line of a prompt\nsecond line\nthird line");
      await wait(400);
      document.querySelector(".send-btn").click();
      await wait(20);
    }
    send({ working: true, state: "working", upsert: [{ id: "local1", ord: 3e9, kind: "user", live: true, local: "sending", text: "first line of a prompt\nsecond line\nthird line" }] });
    await wait(500);
    const u = { id: "u1", ord: ord++, kind: "user", text: "first line of a prompt\nsecond line\nthird line" };
    items.push(u);
    send({ upsert: [u], remove: ["local1", ...dropFirst()] });
    await wait(700);

    phase = "tools";
    send({ upsert: [{ id: "live-t", ord: 1.9e9, kind: "thought", live: true, text: "**Planning** the steps" }] });
    await wait(400);
    for (let k = 0; k < 4; k += 1) {
      const t = tool(`t${k}`, "running", `sleep 1; echo step${k}`);
      items.push(t);
      send({ upsert: [t], remove: ["live-t", `live-a${k - 1}`, ...dropFirst()] });
      await wait(450);
      send({ upsert: [Object.assign({}, t, { tool: Object.assign({}, t.tool, { status: "done" }) })] });
      await wait(450);
      for (let n = 20; n <= 60; n += 20) {
        send({ upsert: [{ id: `live-a${k}`, ord: 1.9e9, kind: "agent", live: true, text: `It printed step${k}. `.repeat(n / 20) }] });
        if (n === 20) {
          await new Promise((res) => requestAnimationFrame(() => requestAnimationFrame(res)));
          // The work area gives way to the text in place: it fades out laid over the text, which
          // appears where it was without growing in from nothing.
          const area = document.querySelector("[data-slot='blocks'] > [data-block-id='live']");
          const text = document.querySelector(`[data-slot='blocks'] > [data-block-id='live-a${k}']`);
          const grows = text ? text.getAnimations().some((a) => a.effect && a.effect.getKeyframes().some((f) => "height" in f)) : true;
          // With the avatar resting at the end, the card stays under the text instead.
          const rests = Boolean(area && area.querySelector(".live-area.rest") && area.offsetTop > text.offsetTop);
          handoff.push({ overlaid: rests || Boolean(area && area.style.position === "absolute" && Math.abs(area.offsetTop - text.offsetTop) < 1), grows });
        }
        await wait(125);
      }
      const a = { id: `a${k}`, ord: ord++, kind: "agent", text: `It printed step${k}. `.repeat(3) };
      items.push(a);
      send({ upsert: [a], remove: [`live-a${k}`, ...dropFirst()] });
      await wait(450);
    }
    phase = "end";
    const fin = { id: "final", ord: ord++, kind: "agent", text: long + long + long };
    items.push(fin);
    send({ working: false, state: "idle", upsert: [fin], remove: [...dropFirst()] });
    await wait(1200);
    on = false;
    const out = {};
    for (const s of steps) {
      const o = out[s.phase] || (out[s.phase] = { worst: 0, total: 0 });
      o.worst = Math.max(o.worst, s.back);
      if (s.back > 0.5) o.total += s.back;
    }
    out.gap = document.documentElement.scrollHeight - window.innerHeight - window.scrollY;
    out.bounced = bounced;
    out.handoff = handoff;
    out.shrank = shrank;
    // A finished turn's work area leaves its room as a spacer under the answer: the end of the
    // content, not of the spacer, is what must be in view.
    const floor = document.querySelector("#root > div[aria-hidden='true']:last-child");
    out.gap -= floor ? floor.offsetHeight : 0;
    return out;
  }, reading);

  const bottom = await run(false);
  const reading = await run(true);
  const fmt = (r) => ["send", "tools", "end"].map((p) => `${p} ${r[p].worst.toFixed(0)}/${r[p].total.toFixed(0)}px`).join(", ");
  console.log(`turn test: at the bottom (worst frame/total back) ${fmt(bottom)}; reading ${fmt(reading)}`);
  assert(!bottom.shrank.length && !reading.shrank.length, `the conversation must never get shorter: ${JSON.stringify({ bottom: bottom.shrank.slice(0, 5), reading: reading.shrank.slice(0, 5) })}`);
  for (const h of bottom.handoff.concat(reading.handoff)) {
    assert(h.overlaid && !h.grows, `the work area giving way to text must fade out over it in place: ${JSON.stringify(h)}`);
  }
  for (const p of ["send", "tools", "end"]) {
    assert(bottom[p].worst <= 3, `at the bottom, ${p}: what was on screen moved back ${bottom[p].worst.toFixed(1)}px in one frame`);
    assert(reading[p].worst <= 1, `reading further up, ${p}: what was on screen moved ${reading[p].worst.toFixed(1)}px in one frame`);
    assert(reading[p].total <= 2, `reading further up, ${p}: what was on screen moved back ${reading[p].total.toFixed(1)}px`);
  }
  // A step that ends up shorter than what it replaced (a thought line giving way to a tool) may let
  // the bottom ease down by that much, a few pixels a frame; never more than that per step.
  assert(bottom.tools.total <= 4 * 24, `at the bottom, new tool steps moved what was on screen back ${bottom.tools.total.toFixed(0)}px in all`);
  assert(bottom.end.total <= 10, `at the bottom, the turn folding moved what was on screen back ${bottom.end.total.toFixed(0)}px in all`);
  assert(bottom.gap <= 1, `at the bottom after the turn the answer's end is in view (gap ${bottom.gap})`);
  assert(Math.abs(bottom.bounced) <= 1, `a stale scroll position from the native side must not leave the bottom (gap ${bottom.bounced})`);
  assert(errors.length === 0, errors.join("\n"));
  await page.close();
}

// TeX math: inline $...$ and displayed $$...$$ render with the bundled KaTeX (no network), a
// displayed formula too wide for an iPhone scrolls inside its own box, a formula in a wide table's
// last column does not widen the page (KaTeX's hidden MathML copy is absolutely positioned and once
// escaped the table's scroll box, which let the whole page be dragged sideways), and while a formula
// streams in its TeX never shows as text.
const MATH_TEXT = "真正决定破损率的是两个主开关：\n\n1. **主开关 1：总更新步长积分 $\\sum \\eta_t$**（权重偏离底座的总距离）\n   - 凡是 $\\sum \\eta_t \\le 9.6\\text{e-}3$ 的实验，破损率稳定在 `4.3%–6.4%`；\n   - *Clean 为 ~22.5k 零脏尾宽池、$\\sum \\eta_t \\approx 6.25\\text{e-}3$ 退火到底。*\n\n余弦退火的学习率：\n\n$$\n\\eta_t = \\eta_{\\min} + \\frac{1}{2}(\\eta_{\\max} - \\eta_{\\min})\\left(1 + \\cos\\frac{t\\pi}{T}\\right)\n$$\n\n累计步长 $$\\sum_{t=1}^{T} \\eta_t = T\\eta_{\\min} + \\frac{T}{2}(\\eta_{\\max}-\\eta_{\\min}) + \\sum_{t=1}^{T}\\frac{\\eta_{\\max}-\\eta_{\\min}}{2}\\cos\\frac{t\\pi}{T} \\approx \\frac{T}{2}(\\eta_{\\max}+\\eta_{\\min})$$\n\n| 实验 | 起点与峰值 lr | 轮数（等效遍数） | 1ep 末 Loss | 终点 Loss | 单条看几遍 | 总步数 | **累积学习率积分 $\\sum \\eta_t$** |\n|---|---|---|---|---|---|---|---|\n| 2.1 | 1e-5 | 3 | 0.82 | 0.61 | 3 | 1200 | $9.6\\text{e-}3$ |\n\n价格 $5 和 $6 不是公式。";

// Mac trackpad and wheel while an answer streams in at the bottom. Mac Catalyst's WKWebView moves its
// native scroll view first; the page gets the wheel event and then the scroll event frames later, and
// the momentum after the fingers lift comes without wheel events. Build 50 kept following the bottom
// through all of it and put the old position back: scrolling up barely moved and shook. Emulated here
// in that order: move, then the wheel event, then (from Chromium) the scroll event.
async function runWheelTest(browser, baseUrl) {
  const page = await webkitPage(browser, { viewport: { width: 1024, height: 768 }, colorScheme: "light" });
  const errors = [];
  page.on("pageerror", (e) => errors.push(`pageerror: ${e.message}`));
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=mac`, { waitUntil: "networkidle" });
  await page.waitForTimeout(300);
  const r = await page.evaluate(async () => {
    const send = (m) => window.SwarmChat.receive(Object.assign({ type: "patch", sessionId: "demo-chat-1" }, m));
    const wait = (ms) => new Promise((res) => setTimeout(res, ms));
    const frame = () => new Promise((res) => requestAnimationFrame(() => res()));
    const PARA = "Lighthouses guided ships past reefs and headlands for centuries, first with open fires and later with lamps and lenses. ";
    const TEXT = Array.from({ length: 40 }, (_, i) => `${i + 1}. ${PARA.repeat(2)}`).join("\n\n");
    send({ state: "working", upsert: [{ id: "u899", ord: 899, kind: "user", text: "Tell me about lighthouses." }] });
    let n = 0;
    let streaming = true;
    (async () => {
      while (streaming && n < TEXT.length) {
        n = Math.min(TEXT.length, n + 12);
        send({ upsert: [{ id: "live900", ord: 900, kind: "agent", live: true, text: TEXT.slice(0, n) }] });
        await wait(60);
      }
    })();
    await wait(1500);
    const max = () => document.documentElement.scrollHeight - window.innerHeight;
    const atBottomBefore = max() - window.scrollY;
    // Where the reader is, measured on the content: the scroll position less the top of the user's
    // message. Content added above it (the Earlier messages button showing once the demo's request
    // for older items times out after 8 s) moves the scroll position with it, so what is on screen
    // stays put; that is not the reader's scroll, nor a pull.
    const at = () => -document.querySelector('[data-block-id="u899"]').getBoundingClientRect().top;
    const start = at();
    // Trackpad: 12 small steps up, each a native move followed by its wheel event.
    let expect = start;
    let pulledDown = 0;
    let last = at();
    const watch = () => { if (at() > last + 1) pulledDown = Math.max(pulledDown, at() - last); last = at(); };
    for (let i = 0; i < 12; i += 1) {
      window.scrollTo(0, window.scrollY - 6);
      expect -= 6;
      window.dispatchEvent(new WheelEvent("wheel", { deltaY: -6 }));
      last = at();
      await frame();
      watch();
    }
    // Momentum: native moves only.
    for (let i = 0; i < 10; i += 1) {
      window.scrollTo(0, window.scrollY - 4);
      expect -= 4;
      last = at();
      await frame();
      watch();
    }
    for (let i = 0; i < 60; i += 1) { await frame(); watch(); }
    const afterUp = at();
    // Back down to the end with the wheel: the bottom is followed again.
    for (let i = 0; i < 40 && max() - window.scrollY > 2; i += 1) {
      window.scrollTo(0, Math.min(max(), window.scrollY + 40));
      window.dispatchEvent(new WheelEvent("wheel", { deltaY: 40 }));
      await frame();
    }
    await wait(600);
    streaming = false;
    await wait(1000);
    const gapAfter = max() - window.scrollY;
    return { atBottomBefore, start, expect, afterUp, pulledDown, gapAfter };
  });
  console.log(`wheel mac: moved up ${(r.start - r.afterUp).toFixed(0)}px of ${(r.start - r.expect).toFixed(0)}, pulled down ${r.pulledDown.toFixed(0)}px, bottom gap after ${r.gapAfter.toFixed(0)}px`);
  assert(r.atBottomBefore <= 30, `wheel: not following the bottom before scrolling (gap ${r.atBottomBefore})`);
  assert(Math.abs(r.afterUp - r.expect) <= 2, `wheel: scrolled to ${r.afterUp}, expected ${r.expect}`);
  assert(r.pulledDown <= 1, `wheel: pulled back down ${r.pulledDown}px while the reader scrolled up`);
  assert(r.gapAfter <= 2, `wheel: back at the end the bottom must be followed again (gap ${r.gapAfter})`);
  assert(errors.length === 0, `Wheel test errors:\n${errors.join("\n")}`);
  await page.close();
}

// A long reply that arrives at once, then keeps streaming in big chunks (agy on a long Markdown
// answer, or a reconnect mid-answer). Build 50 wrapped every new character in its own fading span:
// over 6,000 opacity animations ran at once on the Mac and the web view stalled with the text drawn
// as grey boxes. Now a frame's run is one span, a big jump shows without fading, and spans unwrap
// as they finish.
async function runBulkStreamTest(browser, baseUrl) {
  const page = await webkitPage(browser, { viewport: { width: 1024, height: 768 }, colorScheme: "light" });
  const errors = [];
  page.on("pageerror", (e) => errors.push(`pageerror: ${e.message}`));
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=mac`, { waitUntil: "networkidle" });
  await page.waitForTimeout(300);
  const r = await page.evaluate(async () => {
    const send = (m) => window.SwarmChat.receive(Object.assign({ type: "patch", sessionId: "demo-chat-1" }, m));
    const wait = (ms) => new Promise((res) => setTimeout(res, ms));
    const row = (i) => `| ${i} | 实验 ${i} 的 RSI-Exam 分数 0.${2000 + i} | 比 base 高 0.0${i % 9} |`;
    const para = (i) => `${i}. **段落 ${i}**：永竞 midtrain 起点 3ep 填分 0.2185，低于 Base 0.2307，补填 Inference 之后再看。`;
    const parts = [];
    for (let i = 0; i < 60; i += 1) parts.push(i % 3 ? para(i) : `| a | b | c |\n|---|---|---|\n${row(i)}\n${row(i + 1)}`);
    const TEXT = parts.join("\n\n");
    let maxSpans = 0;
    let maxAnims = 0;
    let sampling = true;
    const tick = () => {
      maxSpans = Math.max(maxSpans, document.querySelectorAll(".text-in").length);
      maxAnims = Math.max(maxAnims, document.getAnimations().filter((a) => a.playState === "running").length);
      if (sampling) requestAnimationFrame(tick);
    };
    requestAnimationFrame(tick);
    send({ state: "working", upsert: [{ id: "u899", ord: 899, kind: "user", text: "汇总一下" }] });
    let n = Math.floor(TEXT.length / 2);
    send({ upsert: [{ id: "live900", ord: 900, kind: "agent", live: true, text: TEXT.slice(0, n) }] });
    while (n < TEXT.length) {
      await wait(125);
      n = Math.min(TEXT.length, n + 60);
      send({ upsert: [{ id: "live900", ord: 900, kind: "agent", live: true, text: TEXT.slice(0, n) }] });
    }
    await wait(1500);
    const leftover = document.querySelectorAll(".text-in").length;
    sampling = false;
    return { chars: TEXT.length, maxSpans, maxAnims, leftover };
  });
  console.log(`bulk stream: ${r.chars} chars, max fading spans ${r.maxSpans}, max running animations ${r.maxAnims}, left after 1.5s ${r.leftover}`);
  assert(r.maxSpans <= 150, `bulk stream: ${r.maxSpans} fading spans at once`);
  assert(r.maxAnims <= 150, `bulk stream: ${r.maxAnims} animations running at once`);
  assert(r.leftover === 0, `bulk stream: ${r.leftover} spans left after the text caught up`);
  assert(errors.length === 0, `Bulk stream errors:\n${errors.join("\n")}`);
  await page.close();
}

async function runMathTest(browser, baseUrl, outDir) {
  const errors = [];
  const requests = [];
  for (const scheme of ["light", "dark"]) {
    const page = await browser.newPage({ viewport: { width: 393, height: 852 }, colorScheme: scheme, deviceScaleFactor: 2 });
    page.on("pageerror", (e) => errors.push(`math-${scheme}: pageerror ${e.message}`));
    page.on("console", (m) => { if (m.type() === "error") errors.push(`math-${scheme}: console.error ${m.text()}`); });
    page.on("request", (r) => { if (!r.url().startsWith(baseUrl)) requests.push(r.url()); });
    await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
    await page.waitForTimeout(300);
    await page.evaluate((text) => {
      window.SwarmChat.receive({ type: "patch", sessionId: "demo-chat-1", upsert: [{ id: "s-math", ord: 990, kind: "agent", text }] });
    }, MATH_TEXT);
    await page.waitForTimeout(300);
    await page.evaluate(() => document.fonts.ready);
    const r = await page.evaluate(() => {
      const body = document.querySelector('[data-block-id="s-math"] .agent-body');
      const boxes = [...body.querySelectorAll(".md-math")];
      const copy = window.SwarmMarkdown.mathToTex(body.cloneNode(true)).textContent;
      return {
        inline: body.querySelectorAll(".katex:not(.katex-display .katex)").length,
        display: boxes.length,
        errors: body.querySelectorAll(".katex-error").length,
        raw: /\$\\|\\sum|\\eta/.test([...body.querySelectorAll("p, li")].map((n) => {
          const c = n.cloneNode(true); c.querySelectorAll(".katex").forEach((k) => k.remove()); return c.textContent;
        }).join(" ")),
        dollars: body.textContent.includes("$5 和 $6"),
        scrolls: boxes.map((b) => b.scrollWidth - b.clientWidth),
        right: Math.max(...boxes.map((b) => b.getBoundingClientRect().right)),
        pageWidth: document.documentElement.clientWidth,
        bodyOverflow: document.documentElement.scrollWidth - document.documentElement.clientWidth,
        font: document.fonts.check("16px KaTeX_Main") && [...document.fonts].some((f) => f.family.includes("KaTeX_Main") && f.status === "loaded"),
        copy,
      };
    });
    await page.evaluate(() => document.querySelector('[data-block-id="s-math"]').scrollIntoView({ block: "start" }));
    await page.waitForTimeout(150);
    const file = path.join(outDir, `math-iphone-${scheme}.png`);
    await page.screenshot({ path: file });
    console.log("wrote", file);
    assert(r.inline >= 3 && r.display >= 2, `formulas render (${r.inline} inline, ${r.display} displayed)`);
    assert(r.errors === 0, `no KaTeX errors (${r.errors})`);
    assert(!r.raw, "no TeX left as text");
    assert(r.dollars, "prices stay text");
    assert(Math.max(...r.scrolls) > 20, `a long displayed formula scrolls sideways (${r.scrolls})`);
    assert(r.right <= r.pageWidth + 1 && r.bodyOverflow <= 1, `formulas stay inside the page (${r.right}, ${r.bodyOverflow})`);
    assert(r.font, "KaTeX fonts load from the bundle");
    assert(r.copy.includes("$\\sum \\eta_t$") && r.copy.includes("$$\\eta_t = "), `copied text keeps the TeX (${r.copy.slice(0, 120)})`);
    await page.close();
  }
  assert(requests.length === 0, `no network outside the bundle: ${requests.join(", ")}`);

  // Streaming: the text on screen never holds TeX source, and ends equal to a plain render.
  const page = await browser.newPage({ viewport: { width: 393, height: 852 }, colorScheme: "light" });
  page.on("pageerror", (e) => errors.push(`math-stream: pageerror ${e.message}`));
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(300);
  const s = await page.evaluate(async (TEXT) => {
    const send = (m) => window.SwarmChat.receive(Object.assign({ type: "patch", sessionId: "demo-chat-1" }, m));
    const wait = (ms) => new Promise((r) => setTimeout(r, ms));
    let leaks = [];
    let sampling = true;
    const tick = () => {
      const el = document.querySelector('[data-block-id="live950"] .agent-body');
      if (el) {
        const c = el.cloneNode(true);
        c.querySelectorAll(".katex, code").forEach((k) => k.remove());
        if (/\\[a-z]+|\$\$/.test(c.textContent)) leaks.push(c.textContent.slice(-60));
      }
      if (sampling) requestAnimationFrame(tick);
    };
    requestAnimationFrame(tick);
    send({ state: "working" });
    let n = 0;
    while (n < TEXT.length) {
      n = Math.min(TEXT.length, n + 5 + Math.floor(Math.random() * 9));
      send({ upsert: [{ id: "live950", ord: 950, kind: "agent", live: true, text: TEXT.slice(0, n) }] });
      await wait(60);
    }
    send({ state: "idle", remove: ["live950"], upsert: [{ id: "s950", ord: 950, kind: "agent", text: TEXT }] });
    await wait(1500);
    sampling = false;
    const el = document.querySelector('[data-block-id="s950"] .agent-body');
    const tmp = document.createElement("div");
    tmp.innerHTML = window.SwarmMarkdown.render(TEXT);
    const norm = (x) => x.replace(/\s+/g, " ").trim();
    return { leaks: leaks.slice(0, 3), count: leaks.length, same: el && norm(el.textContent) === norm(tmp.textContent) };
  }, MATH_TEXT);
  await page.close();
  assert(s.count === 0, `TeX showed as text while streaming (${s.count} frames): ${JSON.stringify(s.leaks)}`);
  assert(s.same, "streamed math ends equal to a plain render");
  assert(errors.length === 0, `Math test errors:\n${errors.join("\n")}`);
  console.log("math test: PASSED");
}

async function runPendingTrayTest(browser, baseUrl, outDir) {
  const errors = [];

  // 1. Visual showcase shots (Mac + iPhone, Light + Dark) with sending (quoted, inline in the transcript), queued (with thumbnail), failed, and scroll-to-bottom button clear of tray
  const shotCases = [
    { name: "pending-tray-mac", platform: "mac", width: 980, height: 820 },
    { name: "pending-tray-iphone", platform: "ios", width: 393, height: 852 },
  ];
  for (const c of shotCases) {
    for (const scheme of ["light", "dark"]) {
      const page = await browser.newPage({
        viewport: { width: c.width, height: c.height },
        colorScheme: scheme,
        deviceScaleFactor: 2,
      });
      page.on("pageerror", (e) => errors.push(`${c.name}-${scheme}: pageerror ${e.message}`));
      page.on("console", (m) => {
        if (m.type() === "error") errors.push(`${c.name}-${scheme}: console.error ${m.text()}`);
      });

      await page.goto(`${baseUrl}/index.html?demo=chat&platform=${c.platform}`, { waitUntil: "networkidle" });
      await page.waitForTimeout(200);
      await page.evaluate(() => {
        window.SwarmChat.receive({
          type: "patch",
          sessionId: "demo-chat-1",
          working: true,
          state: "working",
          remove: ["s9"],
          upsert: [
            {
              id: "p-sending",
              ord: 3000000001,
              kind: "user",
              live: true,
              local: "sending",
              text: "> Private Liquid Glass switch with @supports fallback\n\n开始检查待发区在浅深色下的对齐细节",
            },
            {
              id: "p-queued",
              ord: 3000000002,
              kind: "user",
              queued: true,
              text: "Also check how a queued message with an attached mockup looks above the composer.",
              media: [{
                id: "pm-1",
                name: "mockup.svg",
                mime: "image/svg+xml",
                url: "demo/sample.svg",
                thumbUrl: "demo/sample.svg",
              }],
            },
            {
              id: "p-failed",
              ord: 3000000003,
              kind: "user",
              live: true,
              local: "failed",
              text: "Ship build 54 to TestFlight once Playwright passes.",
            },
          ],
        });
      });
      await page.waitForTimeout(220);

      // Scroll up: the tray stays put above the composer
      await page.evaluate(() => {
        window.dispatchEvent(new Event("touchstart"));
        window.scrollTo(0, 0);
      });
      await page.waitForTimeout(30);
      await page.evaluate(() => window.dispatchEvent(new Event("touchend")));
      await page.waitForTimeout(160);

      const layout = await page.evaluate(() => {
        const tray = document.getElementById("pending-tray");
        const cards = [...tray.querySelectorAll(".pending-card")];
        const box = document.querySelector(".composer-box");
        const dock = document.getElementById("composer-dock");
        const userBubble = document.querySelector("#root .block-user .user-text");
        const trayRect = tray.getBoundingClientRect();
        const boxRect = box.getBoundingClientRect();
        const cardRects = cards.map((el) => el.getBoundingClientRect());
        const clippedCards = cards.filter((el) => el.scrollHeight > el.clientHeight + 2).length;
        const retryEl = tray.querySelector("[data-retry]");
        const discardEl = tray.querySelector("[data-discard]");
        const failedCardRect = retryEl ? retryEl.closest(".pending-card").getBoundingClientRect() : null;
        const retryRect = retryEl ? retryEl.getBoundingClientRect() : null;
        const discardRect = discardEl ? discardEl.getBoundingClientRect() : null;
        const cardStyle = getComputedStyle(cards[0]);
        const surfaceStyle = getComputedStyle(cards[0].querySelector(".pending-surface"));
        const boxStyle = getComputedStyle(box);
        const userStyle = userBubble ? getComputedStyle(userBubble) : null;
        const root = document.getElementById("root");
        const rootStyle = getComputedStyle(root);
        const userCol = root.getBoundingClientRect().width
          - parseFloat(rootStyle.paddingLeft) - parseFloat(rootStyle.paddingRight);
        const expectedMaxWidth = userCol - Math.max(44, userCol * 0.22);
        const pendingList = tray.querySelector(".pending-list");
        const pendingListStyle = getComputedStyle(pendingList);
        const actualMaxCardWidth = parseFloat(pendingListStyle.maxWidth)
          - parseFloat(pendingListStyle.paddingLeft) - parseFloat(pendingListStyle.paddingRight);
        return {
          cardCount: cards.length,
          clippedCards,
          retryVisible: Boolean(retryRect && failedCardRect && retryRect.height >= 26 && retryRect.bottom <= failedCardRect.bottom + 1),
          discardVisible: Boolean(discardRect && failedCardRect && discardRect.height >= 26 && discardRect.bottom <= failedCardRect.bottom + 1),
          transcriptPending: document.querySelectorAll("#root .block-user").length,
          sendingInline: (() => {
            const users = [...document.querySelectorAll("#root .block-user")];
            const last = users[users.length - 1];
            return Boolean(last && /开始检查待发区/.test(last.textContent) && !/开始检查待发区/.test(tray.textContent));
          })(),
          overflow: document.documentElement.scrollWidth - window.innerWidth,
          trayTop: trayRect.top,
          trayBottom: trayRect.bottom,
          boxTop: boxRect.top,
          boxRight: boxRect.right,
          boxLeft: boxRect.left,
          readW: parseFloat(getComputedStyle(document.documentElement).getPropertyValue("--read-w")),
          rootTextLeft: document.getElementById("root").getBoundingClientRect().left + parseFloat(getComputedStyle(document.getElementById("root")).paddingLeft),
          rootTextRight: document.getElementById("root").getBoundingClientRect().right - parseFloat(getComputedStyle(document.getElementById("root")).paddingRight),
          maxCardRight: Math.max(...cardRects.map((r) => r.right)),
          maxCardWidth: Math.max(...cardRects.map((r) => r.width)),
          expectedMaxWidth,
          actualMaxCardWidth,
          cardOverflow: cardStyle.overflow,
          cardBoxShadow: cardStyle.boxShadow,
          boxBoxShadow: boxStyle.boxShadow,
          cardBg: cardStyle.backgroundColor,
          boxBg: boxStyle.backgroundColor,
          cardRadius: cardStyle.borderRadius,
          userRadius: userStyle ? userStyle.borderRadius : null,
          surfacePadding: surfaceStyle.padding,
          userPadding: userStyle ? userStyle.padding : null,
          dockHeight: dock.getBoundingClientRect().height,
          dockVar: parseFloat(getComputedStyle(document.documentElement).getPropertyValue("--dock-height")),
          rootPad: parseFloat(getComputedStyle(document.getElementById("root")).paddingBottom),
          hasSentCopy: /\bSent\b/.test(tray.textContent),
          spinnerCount: tray.querySelectorAll(".spinner, .pending-lead").length,
          pendingFontSize: parseFloat(getComputedStyle(tray.querySelector(".pending-text")).fontSize),
          bodyFontSize: parseFloat(getComputedStyle(document.body).fontSize),
          pendingColor: getComputedStyle(tray.querySelector(".pending-text")).color,
          secondaryColor: (() => {
            const probe = document.createElement("span");
            probe.style.color = "var(--ink2)";
            document.body.appendChild(probe);
            const c = getComputedStyle(probe).color;
            probe.remove();
            return c;
          })(),
        };
      });
      assert(layout.cardCount === 2, `${c.name}-${scheme}: expected 2 tray cards, queued and failed (got ${layout.cardCount})`);
      assert(layout.sendingInline, `${c.name}-${scheme}: a sending message must be the newest transcript bubble, not a tray card`);
      assert(layout.clippedCards === 0, `${c.name}-${scheme}: pending cards must not flex-shrink/clip (${layout.clippedCards})`);
      assert(layout.retryVisible && layout.discardVisible, `${c.name}-${scheme}: failed Retry/Discard buttons must stay fully visible inside card`);
      assert(layout.overflow <= 1, `${c.name}-${scheme}: horizontal overflow ${layout.overflow}px`);
      assert(layout.trayBottom <= layout.boxTop - 4, `${c.name}-${scheme}: tray (${layout.trayBottom}) must sit above composer (${layout.boxTop})`);
      assert(Math.abs(layout.maxCardRight - layout.boxRight) <= 2, `${c.name}-${scheme}: pending cards right edge (${layout.maxCardRight}) must align with composer (${layout.boxRight})`);
      assert(Math.abs(layout.actualMaxCardWidth - layout.expectedMaxWidth) <= 1, `${c.name}-${scheme}: pending max-width (${layout.actualMaxCardWidth}) must match .user-text max-width (${layout.expectedMaxWidth})`);
      if (c.platform === "mac") {
        // A wide window: messages and the composer share one centred column of --read-w.
        assert(Math.abs(layout.boxRight - layout.boxLeft - layout.readW) <= 1, `${c.name}-${scheme}: composer width (${layout.boxRight - layout.boxLeft}) must be --read-w (${layout.readW})`);
        assert(Math.abs(layout.boxLeft - layout.rootTextLeft) <= 1 && Math.abs(layout.boxRight - layout.rootTextRight) <= 1, `${c.name}-${scheme}: composer (${layout.boxLeft}-${layout.boxRight}) must line up with the text column (${layout.rootTextLeft}-${layout.rootTextRight})`);
      }
      assert(layout.cardOverflow === "visible", `${c.name}-${scheme}: .pending-card overflow must be visible for Liquid Glass (got ${layout.cardOverflow})`);
      assert(layout.cardBoxShadow === layout.boxBoxShadow, `${c.name}-${scheme}: .pending-card glass shadow (${layout.cardBoxShadow}) must match .composer-box (${layout.boxBoxShadow})`);
      assert(layout.cardBg === layout.boxBg, `${c.name}-${scheme}: .pending-card glass background (${layout.cardBg}) must match .composer-box (${layout.boxBg})`);
      if (layout.userRadius) {
        assert(layout.cardRadius === layout.userRadius, `${c.name}-${scheme}: .pending-card radius (${layout.cardRadius}) must match .user-text (${layout.userRadius})`);
        assert(layout.surfacePadding === layout.userPadding, `${c.name}-${scheme}: .pending-surface padding (${layout.surfacePadding}) must match .user-text (${layout.userPadding})`);
      }
      assert(Math.abs(layout.dockVar - layout.dockHeight) <= 1, `${c.name}-${scheme}: --dock-height (${layout.dockVar}) must match dock height (${layout.dockHeight})`);
      assert(layout.rootPad >= layout.dockHeight + 16, `${c.name}-${scheme}: #root padding-bottom (${layout.rootPad}) must clear dock (${layout.dockHeight})`);
      assert(!layout.hasSentCopy, `${c.name}-${scheme}: tray must not show confusing "Sent" label`);
      assert(layout.spinnerCount === 0, `${c.name}-${scheme}: pending tray must not show loading spinners (${layout.spinnerCount})`);
      assert(Math.abs(layout.pendingFontSize - layout.bodyFontSize) <= 0.5, `${c.name}-${scheme}: pending text (${layout.pendingFontSize}px) must match body font (${layout.bodyFontSize}px)`);
      assert(layout.pendingColor === layout.secondaryColor, `${c.name}-${scheme}: pending text color (${layout.pendingColor}) must use secondary color (${layout.secondaryColor})`);

      const file = path.join(outDir, `${c.name}-${scheme}.png`);
      await page.screenshot({ path: file });
      console.log("wrote", file);
      await page.close();
    }
  }

  // 2. Functional lifecycle assertions: dedup race, intentional double-send, DB commit migration, Retry/Discard/Media actions, pointer pass-through, Home hide
  const page = await browser.newPage({ viewport: { width: 393, height: 852 }, colorScheme: "light" });
  page.on("pageerror", (e) => errors.push(`pending-fn: pageerror ${e.message}`));
  page.on("console", (m) => {
    if (m.type() === "error") errors.push(`pending-fn: console.error ${m.text()}`);
  });
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(160);

  // Initial demo chat has s9 (queued: true) -> must be in #pending-tray, NOT in #root
  const initState = await page.evaluate(() => ({
    trayCount: document.querySelectorAll("#pending-tray .pending-card").length,
    trayText: document.getElementById("pending-tray").textContent,
    rootUsers: [...document.querySelectorAll("#root .block-user")].map((el) => el.textContent),
  }));
  assert(initState.trayCount === 1 && initState.trayText.includes("Queued"), `demo queued item must live in #pending-tray: ${JSON.stringify(initState)}`);
  assert(!initState.rootUsers.some((t) => t.includes("queued message")), "queued item must not appear in #transcript");

  // Clear s9 and test SSE-before-HTTP race condition (the exact dual-bubble bug)
  await page.evaluate(() => {
    window.SwarmChat.receive({
      type: "setSession",
      sessionId: "pending-race",
      state: "working",
      working: true,
      items: [{ id: "u0", ord: 1, kind: "user", text: "Hello" }],
    });
  });
  await page.waitForTimeout(80);

  // Step A: local "sending" arrives first: it is the newest transcript bubble at once, not a tray card
  await page.evaluate(() => {
    window.SwarmChat.receive({
      type: "patch",
      sessionId: "pending-race",
      upsert: [{ id: "local1", ord: 3000000001, kind: "user", live: true, local: "sending", text: "开始" }],
    });
  });
  await page.waitForSelector('#root [data-block-id="local1"]', { timeout: 3000 });

  const raceCheck = await page.evaluate(async () => {
    const frame = () => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));
    // Blocks still fading out (.leaving) are on their way out of the DOM; count the block elements.
    const bubbles = (text) => [...document.querySelectorAll("#root [data-block-id]")]
      .filter((el) => !el.classList.contains("leaving"))
      .filter((el) => [...el.querySelectorAll(".block-user .user-text")].some((t) => t.textContent === text));
    const lastBubbleText = () => {
      const all = [...document.querySelectorAll("#root [data-block-id]:not(.leaving) .block-user .user-text")];
      return all.length ? all[all.length - 1].textContent : null;
    };
    const firstEl = bubbles("开始").pop();
    const trayEmptyAtSend = document.getElementById("pending-tray").hidden;

    // Step B: SSE delivers swarmd's live copy BEFORE HTTP removes local1: same bubble, no second one
    window.SwarmChat.receive({
      type: "patch",
      sessionId: "pending-race",
      upsert: [{ id: "live-1", ord: 2050000001, kind: "user", live: true, text: "开始" }],
    });
    await frame();
    const afterRace = bubbles("开始");
    const reusedEl = afterRace.length === 1 && afterRace[0] === firstEl;
    const countAfterRace = afterRace.length;

    // Step C: HTTP returns and removes local1 -> still one bubble
    window.SwarmChat.receive({ type: "patch", sessionId: "pending-race", remove: ["local1"] });
    await frame();
    const countAfterHttp = bubbles("开始").length;

    // Agent steps written while the message waits for agy stay above it
    window.SwarmChat.receive({
      type: "patch",
      sessionId: "pending-race",
      upsert: [{ id: "s5", ord: 5, kind: "agent", text: "still working on the earlier request" }],
    });
    await frame();
    const staysNewest = lastBubbleText() === "开始";

    // Step D: an intentional second identical send shows two bubbles
    window.SwarmChat.receive({
      type: "patch",
      sessionId: "pending-race",
      upsert: [{ id: "local2", ord: 3000000002, kind: "user", live: true, local: "sending", text: "开始" }],
    });
    await frame();
    const countDouble = bubbles("开始").length;

    // Step E: SSE delivers live-2 -> still two (local2 dedups against live-2)
    window.SwarmChat.receive({
      type: "patch",
      sessionId: "pending-race",
      upsert: [{ id: "live-2", ord: 2050000002, kind: "user", live: true, text: "开始" }],
    });
    await frame();
    const countDoubleRace = bubbles("开始").length;

    // Step F: both are saved -> the same two bubbles, tray never used
    window.SwarmChat.receive({
      type: "patch",
      sessionId: "pending-race",
      remove: ["live-1", "live-2", "local2"],
      upsert: [
        { id: "db-1", ord: 6, kind: "user", text: "开始" },
        { id: "db-2", ord: 7, kind: "user", text: "开始" },
      ],
    });
    await frame();
    const countAfterCommit = bubbles("开始").length;
    const trayHiddenAfterCommit = document.getElementById("pending-tray").hidden;

    // Step G: the saved copy arrives BEFORE HTTP removes local3 -> one bubble
    window.SwarmChat.receive({
      type: "patch",
      sessionId: "pending-race",
      upsert: [{ id: "local3", ord: 3000000003, kind: "user", live: true, local: "sending", text: "快速落盘" }],
    });
    await frame();
    window.SwarmChat.receive({
      type: "patch",
      sessionId: "pending-race",
      upsert: [{ id: "db-3", ord: 8, kind: "user", text: "快速落盘" }],
    });
    await frame();
    const fastCount = bubbles("快速落盘").length;

    // Step H: an optimistic queued send (local: "sending", queued: true) goes straight to #pending-tray
    // (never flashes as a blue steer bubble in #root) and reuses the same card when live queued arrives.
    window.SwarmChat.receive({
      type: "patch",
      sessionId: "pending-race",
      upsert: [{ id: "local-q1", ord: 3000000004, kind: "user", live: true, queued: true, local: "sending", text: "排队消息" }],
    });
    await frame();
    const optQueueBubbleCount = bubbles("排队消息").length;
    const optQueueCard = document.querySelector('#pending-tray .pending-card[data-pending-id="local-q1"]');
    const optQueueInTray = Boolean(optQueueCard && optQueueCard.dataset.pendingState === "queued");
    window.SwarmChat.receive({
      type: "patch",
      sessionId: "pending-race",
      upsert: [{ id: "live-q1", ord: 2050000004, kind: "user", live: true, queued: true, text: "排队消息" }],
    });
    await frame();
    const liveQueueCard = document.querySelector('#pending-tray .pending-card[data-pending-id="live-q1"]');
    const optQueueReusedCard = Boolean(optQueueCard && liveQueueCard === optQueueCard);
    const optQueueDedupCount = document.querySelectorAll("#pending-tray .pending-card").length;
    window.SwarmChat.receive({
      type: "patch",
      sessionId: "pending-race",
      remove: ["local-q1"],
    });
    await frame();
    // Dequeued when turn finishes: leaves tray and becomes a blue bubble in #root.
    window.SwarmChat.receive({
      type: "patch",
      sessionId: "pending-race",
      upsert: [{ id: "live-q1", ord: 2050000004, kind: "user", live: true, queued: false, text: "排队消息" }],
    });
    await frame();
    const dequeuedBubbleCount = bubbles("排队消息").length;
    const dequeuedTrayHidden = document.getElementById("pending-tray").hidden;

    return {
      trayEmptyAtSend, countAfterRace, reusedEl, countAfterHttp, staysNewest, countDouble,
      countDoubleRace, countAfterCommit, trayHiddenAfterCommit, fastCount,
      optQueueBubbleCount, optQueueInTray, optQueueReusedCard, optQueueDedupCount,
      dequeuedBubbleCount, dequeuedTrayHidden,
    };
  });

  assert(raceCheck.trayEmptyAtSend, `a sending message must not go to the tray: ${JSON.stringify(raceCheck)}`);
  assert(raceCheck.countAfterRace === 1 && raceCheck.reusedEl, `SSE-before-HTTP race must keep a single bubble without flicker: ${JSON.stringify(raceCheck)}`);
  assert(raceCheck.countAfterHttp === 1, `HTTP cleanup keeps 1 bubble: ${JSON.stringify(raceCheck)}`);
  assert(raceCheck.staysNewest, `a message the agent has not taken in yet stays the newest bubble: ${JSON.stringify(raceCheck)}`);
  assert(raceCheck.countDouble === 2 && raceCheck.countDoubleRace === 2, `intentional second identical send shows 2 bubbles: ${JSON.stringify(raceCheck)}`);
  assert(raceCheck.countAfterCommit === 2 && raceCheck.trayHiddenAfterCommit, `saved copies replace live ones 1:1: ${JSON.stringify(raceCheck)}`);
  assert(raceCheck.fastCount === 1, `fast save suppresses the still-in-flight local item: ${JSON.stringify(raceCheck)}`);
  assert(raceCheck.optQueueBubbleCount === 0 && raceCheck.optQueueInTray, `optimistic queued send must render straight in #pending-tray without a blue bubble: ${JSON.stringify(raceCheck)}`);
  assert(raceCheck.optQueueReusedCard && raceCheck.optQueueDedupCount === 1, `server queued item must reuse optimistic tray card without flicker: ${JSON.stringify(raceCheck)}`);
  assert(raceCheck.dequeuedBubbleCount === 1 && raceCheck.dequeuedTrayHidden, `dequeued item must leave tray and appear as a transcript bubble: ${JSON.stringify(raceCheck)}`);

  // Failed item Retry / Discard + Media preview actions + HomeView hides tray
  await page.evaluate(() => {
    window.__swarmSent = [];
    window.SwarmChat.receive({
      type: "patch",
      sessionId: "pending-race",
      upsert: [{
        id: "local-fail-1",
        ord: 3000000010,
        kind: "user",
        live: true,
        local: "failed",
        text: "Failed upload",
        media: [{ id: "fm-1", name: "shot.svg", mime: "image/svg+xml", url: "demo/sample.svg", thumbUrl: "demo/sample.svg" }],
      }],
    });
  });
  await page.waitForSelector('#pending-tray [data-retry="local-fail-1"]');
  await page.click('#pending-tray [data-media-idx="0"]');
  await page.click('#pending-tray [data-retry="local-fail-1"]');
  await page.click('#pending-tray [data-discard="local-fail-1"]');
  const actions = await page.evaluate(() => window.__swarmSent || []);
  assert(actions.some((m) => m.action === "previewImage" && m.index === 0), `pending media preview works: ${JSON.stringify(actions)}`);
  assert(actions.some((m) => m.action === "retry" && m.itemId === "local-fail-1"), `pending retry works: ${JSON.stringify(actions)}`);
  assert(actions.some((m) => m.action === "discard" && m.itemId === "local-fail-1"), `pending discard works: ${JSON.stringify(actions)}`);

  // Switching to Home hides #pending-tray and keeps empty iOS Home at exact viewport height
  await page.evaluate(() => {
    document.documentElement.style.setProperty("--safe-top", "116px");
    document.documentElement.style.setProperty("--safe-bottom", "34px");
    window.SwarmChat.receive({ type: "setHome", mode: "chat", folders: [], models: [] });
  });
  await page.waitForTimeout(150);
  const homeCheck = await page.evaluate(() => ({
    trayHidden: document.getElementById("pending-tray").hidden,
    trayCards: document.querySelectorAll("#pending-tray .pending-card").length,
    sh: document.documentElement.scrollHeight,
    ih: window.innerHeight,
  }));
  assert(homeCheck.trayHidden && homeCheck.trayCards === 0, `HomeView must hide and clear #pending-tray: ${JSON.stringify(homeCheck)}`);
  assert(homeCheck.sh === homeCheck.ih, `Empty iOS Home must not scroll after leaving pending chat: ${JSON.stringify(homeCheck)}`);

  assert(errors.length === 0, `Pending tray test errors:\n${errors.join("\n")}`);
  await page.close();
  console.log("pending tray test: ALL PASSED");
}

async function runComposerMaskTest(browser, baseUrl, outDir) {
  fs.mkdirSync(outDir, { recursive: true });
  const errors = [];
  const cases = [
    { name: "mac", platform: "mac", width: 980, height: 820, safeTop: 0, safeBottom: 0 },
    { name: "iphone", platform: "ios", width: 393, height: 852, safeTop: 116, safeBottom: 34 },
  ];

  for (const c of cases) {
    for (const scheme of ["light", "dark"]) {
      const page = await browser.newPage({
        viewport: { width: c.width, height: c.height },
        colorScheme: scheme,
        deviceScaleFactor: 2,
      });
      page.on("pageerror", (e) => errors.push(`mask-${c.name}-${scheme}: pageerror ${e.message}`));
      page.on("console", (m) => {
        if (m.type() === "error") errors.push(`mask-${c.name}-${scheme}: console.error ${m.text()}`);
      });

      await page.goto(`${baseUrl}/index.html?demo=chat&platform=${c.platform}`, { waitUntil: "networkidle" });
      await page.evaluate(({ safeTop, safeBottom }) => {
        if (safeTop) document.documentElement.style.setProperty("--safe-top", `${safeTop}px`);
        if (safeBottom) document.documentElement.style.setProperty("--safe-bottom", `${safeBottom}px`);
        // Append extra dense lines at the end so scrolling mid-transcript puts text directly behind & under the composer.
        window.SwarmChat.receive({
          type: "patch",
          sessionId: "demo-chat-1",
          upsert: [{
            id: "s-mask-dense",
            ord: 500,
            kind: "agent",
            text: [
              "Bottom occlusion check paragraph one: scrolling transcript text passing behind the floating Liquid Glass composer must remain legible above the composer midline and fade smoothly into the page background below the midline.",
              "Bottom occlusion check paragraph two: text tucked behind the rounded bottom corners or inside the iPhone safe-area bottom inset must be completely concealed by the solid background color mask with no stray characters peeking underneath.",
              "Bottom occlusion check paragraph three: verifying both light and dark modes across Mac Catalyst and iOS ensures zero color mismatch, zero hard gradient seam, and uninterrupted pointer pass-through.",
              "Bottom occlusion check paragraph four: keeping the composer mask synced to the composer box midline rather than the outer dock height ensures pending messages above the composer are never dimmed.",
            ].join("\n\n"),
          }],
        });
      }, { safeTop: c.safeTop, safeBottom: c.safeBottom });
      await page.waitForTimeout(250);

      // Scroll so dense text sits both behind the composer's upper/lower halves and under its bottom edge.
      await page.evaluate(() => {
        const dense = document.querySelector('[data-block-id="s-mask-dense"]');
        const box = document.querySelector(".composer-box");
        if (dense && box) {
          const dr = dense.getBoundingClientRect();
          const br = box.getBoundingClientRect();
          const targetY = Math.max(0, window.scrollY + dr.top - (br.top - 90));
          window.dispatchEvent(new Event("touchstart"));
          window.scrollTo(0, targetY);
          window.dispatchEvent(new Event("touchend"));
        }
      });
      await page.waitForTimeout(220);

      const file = path.join(outDir, `composer-mask-${c.name}-${scheme}.png`);
      await page.screenshot({ path: file });
      console.log("wrote", file);

      const baseCheck = await page.evaluate(() => {
        const mask = document.getElementById("composer-mask");
        const dock = document.getElementById("composer-dock");
        const box = document.querySelector(".composer-box");
        const maskCs = getComputedStyle(mask);
        const dockCs = getComputedStyle(dock);
        const maskRect = mask.getBoundingClientRect();
        const boxRect = box.getBoundingClientRect();
        const midY = boxRect.top + boxRect.height / 2;

        // Resolve --paper via a probe element so we compare exact computed rgb() values.
        const probe = document.createElement("div");
        probe.style.backgroundColor = "var(--paper)";
        document.body.appendChild(probe);
        const paperRgb = getComputedStyle(probe).backgroundColor;
        probe.remove();

        // Hit-test inside the mask outside .composer-box (under bottom margin & left corner gap).
        const underY = Math.min(window.innerHeight - 2, boxRect.bottom + 4);
        const underHit = document.elementFromPoint(Math.round(window.innerWidth / 2), Math.round(underY));
        const cornerHit = document.elementFromPoint(4, Math.round(boxRect.bottom - 2));

        return {
          exists: Boolean(mask),
          hidden: mask.hidden,
          position: maskCs.position,
          pointerEvents: maskCs.pointerEvents,
          bgImage: maskCs.backgroundImage,
          paperRgb,
          maskZ: parseInt(maskCs.zIndex, 10),
          dockZ: parseInt(dockCs.zIndex, 10),
          maskLeft: maskRect.left,
          maskRight: maskRect.right,
          maskTop: maskRect.top,
          maskBottom: maskRect.bottom,
          boxTop: boxRect.top,
          boxHeight: boxRect.height,
          midY,
          vw: window.innerWidth,
          vh: window.innerHeight,
          underHitIsMask: underHit === mask,
          cornerHitIsMask: cornerHit === mask,
        };
      });

      const expectedPaper = scheme === "light"
        ? "rgb(255, 255, 255)"
        : (c.platform === "mac" ? "rgb(30, 30, 30)" : "rgb(0, 0, 0)");

      assert(baseCheck.exists && !baseCheck.hidden, `${c.name}-${scheme}: #composer-mask must exist and be visible`);
      assert(baseCheck.position === "fixed", `${c.name}-${scheme}: mask must be position:fixed (${baseCheck.position})`);
      assert(baseCheck.pointerEvents === "none", `${c.name}-${scheme}: mask must have pointer-events:none (${baseCheck.pointerEvents})`);
      assert(Math.abs(baseCheck.maskLeft) < 0.5 && Math.abs(baseCheck.maskRight - baseCheck.vw) < 0.5,
        `${c.name}-${scheme}: mask must span full width (${baseCheck.maskLeft}..${baseCheck.maskRight} vs ${baseCheck.vw})`);
      assert(Math.abs(baseCheck.maskTop - baseCheck.midY) < 1,
        `${c.name}-${scheme}: mask top (${baseCheck.maskTop}) must align with composer midline (${baseCheck.midY})`);
      assert(Math.abs(baseCheck.maskBottom - baseCheck.vh) < 1,
        `${c.name}-${scheme}: mask bottom (${baseCheck.maskBottom}) must sit flush with viewport bottom (${baseCheck.vh})`);
      assert(baseCheck.maskZ > 1 && baseCheck.maskZ < baseCheck.dockZ,
        `${c.name}-${scheme}: z-index order must be transcript(1) < mask(${baseCheck.maskZ}) < dock(${baseCheck.dockZ})`);
      assert(baseCheck.paperRgb === expectedPaper,
        `${c.name}-${scheme}: --paper expected ${expectedPaper}, got ${baseCheck.paperRgb}`);
      assert(baseCheck.bgImage.startsWith("linear-gradient(") && baseCheck.bgImage.endsWith(`${expectedPaper} 100%)`),
        `${c.name}-${scheme}: gradient must end at exact page background ${expectedPaper}, got ${baseCheck.bgImage}`);
      assert(/(?:,\s*0|\/\s*0)\)\s*0(?:px|%)/.test(baseCheck.bgImage),
        `${c.name}-${scheme}: gradient must start at 0% opacity (100% transparent), got ${baseCheck.bgImage}`);
      assert(!baseCheck.underHitIsMask && !baseCheck.cornerHitIsMask,
        `${c.name}-${scheme}: mask must never intercept hit-testing`);

      // Dynamic checks: pending tray exclusion, multiline + quote growth, readonly-pill
      const dynCheck = await page.evaluate(async () => {
        const wait = (ms) => new Promise((r) => setTimeout(r, ms));
        const measure = (sel) => {
          const mask = document.getElementById("composer-mask");
          const el = document.querySelector(sel);
          const mr = mask.getBoundingClientRect();
          const er = el ? el.getBoundingClientRect() : null;
          return {
            hidden: mask.hidden,
            maskTop: mr.top,
            maskBottom: mr.bottom,
            elHeight: er ? er.height : 0,
            midY: er ? er.top + er.height / 2 : 0,
            vh: window.innerHeight,
          };
        };

        const before = measure(".composer-box");

        // 1. Add pending tray cards above composer -> mask must stay on .composer-box midline
        window.SwarmChat.receive({
          type: "patch",
          sessionId: "demo-chat-1",
          upsert: [
            { id: "pm-mask-1", ord: 3000000001, kind: "user", queued: true, text: "Queued above composer" },
            { id: "pm-mask-2", ord: 3000000002, kind: "user", live: true, local: "sending", text: "Sending above composer" },
          ],
        });
        await wait(140);
        const withTray = measure(".composer-box");

        // 2. Add quote + 4 lines of text -> .composer-box grows and mask midline follows
        window.SwarmChat.receive({
          type: "command",
          name: "replySelection",
          payload: "Quoted snippet to grow the composer card height",
        });
        const input = document.querySelector(".composer-input");
        input.textContent = "Line 1\nLine 2\nLine 3\nLine 4";
        input.dispatchEvent(new Event("input", { bubbles: true }));
        await wait(160);
        const grown = measure(".composer-box");

        // 3. Read-only mode -> mask aligns to .readonly-pill midline
        window.SwarmChat.receive({
          type: "patch",
          sessionId: "demo-chat-1",
          readOnly: true,
        });
        await wait(140);
        const readOnly = measure(".readonly-pill");

        return { before, withTray, grown, readOnly };
      });

      assert(Math.abs(dynCheck.withTray.maskTop - dynCheck.withTray.midY) < 1 &&
        Math.abs(dynCheck.withTray.maskTop - dynCheck.before.maskTop) < 1,
        `${c.name}-${scheme}: #pending-tray must not shift mask above composer midline: ${JSON.stringify(dynCheck)}`);
      assert(dynCheck.grown.elHeight > dynCheck.before.elHeight + 40,
        `${c.name}-${scheme}: composer must grow with quote + multiline text: ${JSON.stringify(dynCheck)}`);
      assert(Math.abs(dynCheck.grown.maskTop - dynCheck.grown.midY) < 1 &&
        Math.abs(dynCheck.grown.maskBottom - dynCheck.grown.vh) < 1 &&
        dynCheck.grown.maskTop < dynCheck.before.maskTop - 20,
        `${c.name}-${scheme}: mask must dynamically track taller composer midline: ${JSON.stringify(dynCheck)}`);
      assert(!dynCheck.readOnly.hidden && Math.abs(dynCheck.readOnly.maskTop - dynCheck.readOnly.midY) < 1,
        `${c.name}-${scheme}: readOnly pill mask must align to pill midline: ${JSON.stringify(dynCheck.readOnly)}`);

      await page.close();
    }
  }

  assert(errors.length === 0, `Composer mask test errors:\n${errors.join("\n")}`);
  console.log("composer mask test: ALL PASSED");
}

async function runInitialWorkingTest(browser, baseUrl, outDir) {
  fs.mkdirSync(outDir, { recursive: true });
  const errors = [];
  const cases = [
    { name: "mac", platform: "mac", width: 980, height: 820 },
    { name: "iphone", platform: "ios", width: 393, height: 852 },
  ];

  for (const c of cases) {
    for (const scheme of ["light", "dark"]) {
      const page = await browser.newPage({
        viewport: { width: c.width, height: c.height },
        colorScheme: scheme,
        deviceScaleFactor: 2,
      });
      page.on("pageerror", (e) => errors.push(`working-${c.name}-${scheme}: pageerror ${e.message}`));
      page.on("console", (m) => {
        if (m.type() === "error") errors.push(`working-${c.name}-${scheme}: console.error ${m.text()}`);
      });

      await page.goto(`${baseUrl}/index.html?demo=chat&platform=${c.platform}`, { waitUntil: "networkidle" });
      await page.waitForTimeout(200);

      // 1. Previous turn ended with an agent reply; session enters working before any new user
      //    message commits (idle wakeup / pre-commit send) -> zero trailing bottom-left spinner.
      await page.evaluate(() => {
        window.SwarmChat.receive({
          type: "patch",
          sessionId: "demo-chat-1",
          working: true,
          state: "working",
          question: null,
          remove: ["s9"],
        });
      });
      await page.waitForTimeout(160);

      const stateAfterWakeup = await page.evaluate(() => {
        const tailNodes = document.querySelectorAll('.working-tail, [data-slot="working"]').length;
        const straySpinners = [...document.querySelectorAll("#root .spinner")].filter(
          (sp) => !sp.closest(".member-ref-spin, .member-ref, .board-who, .step-state, .board-foot, .state-glyph, .empty-state, .live-row, .live-head")
        ).length;
        return { tailNodes, straySpinners };
      });
      assert(stateAfterWakeup.tailNodes === 0 && stateAfterWakeup.straySpinners === 0,
        `${c.name}-${scheme}: working after previous agent reply must not render trailing bottom spinner: ${JSON.stringify(stateAfterWakeup)}`);

      // 2. User sends a message (committed) and turn enters working state before any thinking/tool/agent arrives
      await page.evaluate(() => {
        window.SwarmChat.receive({
          type: "patch",
          sessionId: "demo-chat-1",
          working: true,
          state: "working",
          question: null,
          upsert: [{
            id: "u-init-work-1",
            ord: 900,
            kind: "user",
            text: "Check the composer mask and initial working state.",
          }],
        });
      });
      await page.waitForTimeout(260);

      const file = path.join(outDir, `working-initial-${c.name}-${scheme}.png`);
      await page.screenshot({ path: file });
      console.log("wrote", file);

      // 3. Full working lifecycle: thinking -> streaming agent -> pending uncommitted send ->
      //    direct tool call -> between steps -> inline working worker spinner preserved.
      const transitions = await page.evaluate(async () => {
        const wait = (ms) => new Promise((r) => setTimeout(r, ms));
        const waitFor = async (pred, timeoutMs = 2000) => {
          const deadline = performance.now() + timeoutMs;
          while (performance.now() < deadline) {
            if (pred()) return true;
            await wait(30);
          }
          return pred();
        };
        const send = (m) => window.SwarmChat.receive(Object.assign({ type: "patch", sessionId: "demo-chat-1" }, m));
        const auditSpinners = () => {
          const tailNodes = document.querySelectorAll('.working-tail, [data-slot="working"]').length;
          const straySpinners = [...document.querySelectorAll("#root .spinner")].filter(
            (sp) => !sp.closest(".member-ref-spin, .member-ref, .board-who, .step-state, .board-foot, .state-glyph, .empty-state, .live-row, .live-head")
          ).length;
          return { tailNodes, straySpinners };
        };

        const initial = auditSpinners();

        send({ upsert: [{ id: "th-init-1", ord: 901, kind: "thought", live: true, text: "**Inspecting CSS**\n\nChecking the mask." }] });
        await waitFor(() => [...document.querySelectorAll(".live-row.running .live-thought-line")].some((el) => el.textContent === "Inspecting CSS"));
        const afterThought = auditSpinners();
        const heads = [...document.querySelectorAll(".live-row.running .live-thought-line")];
        const thoughtHeadline = heads.length ? heads[heads.length - 1].textContent : "";

        // Agent text streaming while still working -> zero bottom-left trailing spinner; inline worker spinner preserved.
        send({
          members: [{ name: "worker-alpha", conversation: "conv-alpha", state: "working" }],
          upsert: [{ id: "ag-init-1", ord: 902, kind: "agent", live: true, text: "Updated the mask while `worker-alpha` runs checks." }],
        });
        await waitFor(() => Boolean(document.querySelector('[data-block-id="ag-init-1"] .member-ref .spinner')));
        const afterAgent = auditSpinners();
        const inlineWorkerSpins = document.querySelectorAll('[data-block-id="ag-init-1"] .member-ref .spinner').length;

        // Pending uncommitted user message (still in #pending-tray) while working -> zero trailing spinner.
        send({
          working: true,
          state: "working",
          upsert: [{ id: "loc-init-2", ord: 3000000001, kind: "user", live: true, local: "sending", text: "Second turn" }],
        });
        await waitFor(() => Boolean(document.querySelector('#pending-tray [data-pending-id="loc-init-2"]')));
        const pendingTurn = auditSpinners();

        // Direct tool call -> tool finishes while turn stays working (between steps) -> zero trailing spinner.
        send({
          remove: ["loc-init-2"],
          upsert: [
            { id: "u-init-work-2", ord: 910, kind: "user", text: "Second turn" },
            { id: "tool-init-2", ord: 911, kind: "tool", tool: { name: "read_file", verb: "Read", icon: "description", summary: "app.css", status: "running" } },
          ],
        });
        await wait(80);
        const duringTool = auditSpinners();

        send({
          working: true,
          state: "working",
          upsert: [
            { id: "tool-init-2", ord: 911, kind: "tool", tool: { name: "read_file", verb: "Read", icon: "description", summary: "app.css", status: "done" } },
            { id: "ag-init-2", ord: 912, kind: "agent", text: "Done checking `app.css`." },
          ],
        });
        await wait(120);
        const betweenSteps = auditSpinners();

        return { initial, afterThought, thoughtHeadline, afterAgent, inlineWorkerSpins, pendingTurn, duringTool, betweenSteps };
      });

      for (const [phase, res] of Object.entries({
        initial: transitions.initial,
        afterThought: transitions.afterThought,
        afterAgent: transitions.afterAgent,
        pendingTurn: transitions.pendingTurn,
        duringTool: transitions.duringTool,
        betweenSteps: transitions.betweenSteps,
      })) {
        assert(res.tailNodes === 0 && res.straySpinners === 0,
          `${c.name}-${scheme} (${phase}): transcript bottom must never render .working-tail or isolated spinner: ${JSON.stringify(res)}`);
      }
      assert(transitions.thoughtHeadline === "Inspecting CSS",
        `${c.name}-${scheme}: thinking shimmer must remain visible: ${JSON.stringify(transitions)}`);

      await page.close();
    }
  }

  // 4. Regression: same-session idle reconnect / full setSession / send must NOT unmount existing
  //    blocks or replay fade-in/fade-out animations across the transcript.
  for (const c of cases) {
    const page = await browser.newPage({
      viewport: { width: c.width, height: c.height },
      colorScheme: "dark",
      deviceScaleFactor: 2,
    });
    page.on("pageerror", (e) => errors.push(`nofade-${c.name}: pageerror ${e.message}`));
    page.on("console", (m) => {
      if (m.type() === "error") errors.push(`nofade-${c.name}: console.error ${m.text()}`);
    });

    await page.goto(`${baseUrl}/index.html?demo=chat&platform=${c.platform}`, { waitUntil: "networkidle" });
    await page.waitForTimeout(160);

    const fadeAudit = await page.evaluate(async () => {
      const wait = (ms) => new Promise((r) => setTimeout(r, ms));
      const sid = "stable-fade-session";
      const baseItems = [
        { id: "u1", ord: 1, kind: "user", ts: 1763700001, text: "First prompt before idle" },
        { id: "t1", ord: 2, kind: "tool", ts: 1763700002, tool: { name: "read_file", verb: "Read", icon: "description", summary: "app.js", status: "done" } },
        { id: "a1", ord: 3, kind: "agent", ts: 1763700005, text: "First settled reply." },
      ];
      window.SwarmChat.receive({
        type: "setSession",
        sessionId: sid,
        state: "idle",
        working: false,
        hasOlder: false,
        members: [{ name: "worker-a", conversation: "conv-a", state: "waiting" }],
        items: baseItems,
      });
      await wait(80);

      // Deliver a second turn incrementally via patch (so blocks originally receive .fade-in).
      const turn2Items = [
        { id: "u2", ord: 4, kind: "user", ts: 1763700010, text: "Second prompt delivered via patch" },
        { id: "t2", ord: 5, kind: "tool", ts: 1763700011, tool: { name: "run_command", verb: "Ran", icon: "terminal", summary: "pytest", status: "done" } },
        { id: "a2", ord: 6, kind: "agent", ts: 1763700015, text: "Second reply that stays on screen while idle." },
      ];
      window.SwarmChat.receive({ type: "patch", sessionId: sid, working: true, state: "working", upsert: turn2Items.slice(0, 2) });
      await wait(60);
      window.SwarmChat.receive({ type: "patch", sessionId: sid, working: false, state: "idle", upsert: [turn2Items[2]] });
      await wait(450);

      const blocksSlot = document.querySelector("[data-slot='blocks']");
      const staleFadeClassesBefore = blocksSlot.querySelectorAll(".fade-in").length;

      // Capture exact DOM references of all existing blocks before idle reconnect + send.
      const existingEls = [...blocksSlot.querySelectorAll(":scope > [data-block-id]")];
      const existingSet = new Set(existingEls);
      const trackedIds = existingEls.map((el) => el.dataset.blockId);

      // Watch for ANY existing element being detached/re-inserted or dropping below opacity 1.
      let detachedExisting = 0;
      let minExistingOpacity = 1;
      let existingFadeClassSeen = 0;
      let existingLeavingSeen = 0;
      const mo = new MutationObserver((records) => {
        for (const rec of records) {
          for (const node of rec.removedNodes) {
            if (existingSet.has(node)) detachedExisting += 1;
          }
        }
      });
      mo.observe(blocksSlot, { childList: true });

      let sampling = true;
      const sample = () => {
        for (const el of existingEls) {
          if (!el.isConnected) detachedExisting += 1;
          const op = parseFloat(getComputedStyle(el).opacity);
          if (!Number.isNaN(op)) minExistingOpacity = Math.min(minExistingOpacity, op);
          if (el.classList.contains("fade-in")) existingFadeClassSeen += 1;
          if (el.classList.contains("leaving")) existingLeavingSeen += 1;
        }
        if (sampling) requestAnimationFrame(sample);
      };
      requestAnimationFrame(sample);

      // Step A: Idle reconnect delivers full same-session setSession (with member state change
      //         and a newly synced historical item).
      const syncedItems = baseItems.concat(turn2Items, [
        { id: "a3", ord: 7, kind: "agent", ts: 1763700020, text: "Synced note after reconnect." },
      ]);
      window.SwarmChat.receive({
        type: "setSession",
        sessionId: sid,
        state: "idle",
        working: false,
        hasOlder: false,
        members: [{ name: "worker-a", conversation: "conv-a", state: "working" }],
        items: syncedItems,
      });
      await wait(120);
      const newSyncedEl = blocksSlot.querySelector('[data-block-id="a3"]');
      const newSyncedFadeClass = Boolean(newSyncedEl && newSyncedEl.classList.contains("fade-in"));
      const newSyncedOpacity = newSyncedEl ? parseFloat(getComputedStyle(newSyncedEl).opacity) : 0;

      // Step B: Working toggles true BEFORE the user message lands (which renames w:t2 -> g:t2),
      //         then pending local send enters #pending-tray (renaming g:t2 -> w:t2), then commits.
      window.SwarmChat.receive({
        type: "patch",
        sessionId: sid,
        working: true,
        state: "working",
      });
      await wait(80);
      window.SwarmChat.receive({
        type: "patch",
        sessionId: sid,
        working: true,
        state: "working",
        upsert: [{ id: "local1", ord: 3000000001, kind: "user", live: true, local: "sending", text: "Message after idle" }],
      });
      await wait(80);
      window.SwarmChat.receive({
        type: "patch",
        sessionId: sid,
        working: true,
        state: "working",
        remove: ["local1"],
        upsert: [{ id: "u3", ord: 8, kind: "user", ts: 1763700030, text: "Message after idle" }],
      });
      await wait(160);

      // Step C: Real composer send (type + submit via Enter on Mac / send-btn on iOS) ->
      //         local pending -> live pending -> DB commit -> live working turn -> idle,
      //         plus a bulk-patch guard check (multiple blocks entering at once must not fade).
      window.__swarmSent = [];
      const composerInput = document.querySelector(".composer-input");
      composerInput.focus();
      composerInput.textContent = "Real end-to-end prompt";
      composerInput.dispatchEvent(new Event("input", { bubbles: true }));
      if (document.documentElement.dataset.platform === "mac") {
        composerInput.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
      } else {
        document.querySelector(".send-btn").click();
      }
      await wait(40);
      const sentFromComposer = (window.__swarmSent || []).filter((m) => m.action === "send").length;
      window.SwarmChat.receive({
        type: "patch",
        sessionId: sid,
        working: true,
        state: "working",
        upsert: [{ id: "local-e2e", ord: 3000000002, kind: "user", live: true, local: "sending", text: "Real end-to-end prompt" }],
      });
      await wait(60);
      window.SwarmChat.receive({
        type: "patch",
        sessionId: sid,
        working: true,
        state: "working",
        upsert: [{ id: "live-u-e2e", ord: 2000000002, kind: "user", live: true, text: "Real end-to-end prompt" }],
      });
      await wait(60);
      window.SwarmChat.receive({
        type: "patch",
        sessionId: sid,
        working: true,
        state: "working",
        remove: ["local-e2e", "live-u-e2e"],
        upsert: [
          { id: "u4", ord: 9, kind: "user", ts: 1763700040, text: "Real end-to-end prompt" },
          { id: "live-th-e2e", ord: 2000000003, kind: "thought", live: true, text: "**Checking**\n\nInspecting state." },
        ],
      });
      await wait(80);
      window.SwarmChat.receive({
        type: "patch",
        sessionId: sid,
        working: true,
        state: "working",
        remove: ["live-th-e2e"],
        upsert: [{ id: "live-ag-e2e", ord: 2000000004, kind: "agent", live: true, text: "Streaming answer cleanly." }],
      });
      await wait(80);
      // Bulk patch of 5 new blocks at once must settle without triggering full-screen fade-in.
      window.SwarmChat.receive({
        type: "patch",
        sessionId: sid,
        working: false,
        state: "idle",
        remove: ["live-ag-e2e"],
        upsert: [
          { id: "bulk-1", ord: 10, kind: "agent", ts: 1763700045, text: "Bulk settled 1" },
          { id: "bulk-2", ord: 11, kind: "user", ts: 1763700046, text: "Bulk settled 2" },
          { id: "bulk-3", ord: 12, kind: "agent", ts: 1763700047, text: "Bulk settled 3" },
          { id: "bulk-4", ord: 13, kind: "user", ts: 1763700048, text: "Bulk settled 4" },
          { id: "bulk-5", ord: 14, kind: "agent", ts: 1763700049, text: "Bulk settled 5" },
        ],
      });
      const bulkFadeClasses = blocksSlot.querySelectorAll('[data-block-id^="bulk-"].fade-in').length;
      const rootOpacity = parseFloat(getComputedStyle(document.getElementById("root")).opacity);
      const transcriptOpacity = parseFloat(getComputedStyle(document.querySelector(".transcript")).opacity);
      await wait(120);

      sampling = false;
      mo.disconnect();

      const allStillConnected = existingEls.every((el) => el.isConnected && blocksSlot.contains(el));
      const tailNodes = document.querySelectorAll('.working-tail, [data-slot="working"]').length;
      return {
        trackedCount: trackedIds.length,
        staleFadeClassesBefore,
        detachedExisting,
        minExistingOpacity,
        existingFadeClassSeen,
        existingLeavingSeen,
        allStillConnected,
        newSyncedFadeClass,
        newSyncedOpacity,
        sentFromComposer,
        bulkFadeClasses,
        rootOpacity,
        transcriptOpacity,
        tailNodes,
      };
    });

    assert(fadeAudit.trackedCount >= 5, `${c.name}: expected >=5 existing blocks tracked (got ${fadeAudit.trackedCount})`);
    assert(fadeAudit.staleFadeClassesBefore === 0, `${c.name}: finished blocks must not retain .fade-in class: ${JSON.stringify(fadeAudit)}`);
    assert(fadeAudit.allStillConnected && fadeAudit.detachedExisting === 0,
      `${c.name}: same-session reconnect/setSession/send must not detach or move existing blocks: ${JSON.stringify(fadeAudit)}`);
    assert(fadeAudit.minExistingOpacity >= 0.999 && fadeAudit.existingFadeClassSeen === 0 && fadeAudit.existingLeavingSeen === 0,
      `${c.name}: existing blocks must stay opacity=1 without fade-in/leaving animations: ${JSON.stringify(fadeAudit)}`);
    assert(!fadeAudit.newSyncedFadeClass && fadeAudit.newSyncedOpacity >= 0.999,
      `${c.name}: same-session setSession snapshot sync must not replay fade-in animation: ${JSON.stringify(fadeAudit)}`);
    assert(fadeAudit.sentFromComposer === 1, `${c.name}: composer send must emit 1 send action: ${JSON.stringify(fadeAudit)}`);
    assert(fadeAudit.bulkFadeClasses === 0 && fadeAudit.rootOpacity >= 0.999 && fadeAudit.transcriptOpacity >= 0.999,
      `${c.name}: bulk patch must not trigger full-screen fade-in or opacity dip: ${JSON.stringify(fadeAudit)}`);
    assert(fadeAudit.tailNodes === 0, `${c.name}: zero .working-tail slots after idle reconnect + send`);

    await page.close();
  }

  assert(errors.length === 0, `Initial working & no-fade test errors:\n${errors.join("\n")}`);
  console.log("initial working & no-fade test: ALL PASSED");
}

// The composer's parts share one centre line, and nothing
// drawn as glass overhangs its box (WebKit paints the glass over the hit area, so a round button
// with a larger ::after turns into a rounded square on the device).
// The composer panel (2026-11-30): on iPhone the same panel at the bottom of the screen and above the
// keyboard (one transition between the two), the model and location pickers, and "@member" written into the draft.
async function runComposerPanelTest(browser, baseUrl, outDir) {
  const shot = async (page, name) => {
    const file = path.join(outDir, `panel-${name}.png`);
    await page.screenshot({ path: file });
    console.log("wrote", file);
  };
  const agy = [
    ["gemini-4-neon-low", "Gemini 4 Neon (Low)"], ["gemini-4-neon-medium", "Gemini 4 Neon (Medium)"],
    ["gemini-4-neon-high", "Gemini 4 Neon (High)"], ["gemini-4-neon-xhigh", "Gemini 4 Neon (XHigh)"],
    ["gemini-4-carbon-low", "Gemini 4 Carbon (Low)"], ["gemini-4-carbon-high", "Gemini 4 Carbon (High)"],
    ["gemini-3.8-flash-medium", "Gemini 3.8 Flash (Medium)"],
  ].map(([id, name]) => ({ id, name }));
  const claude = [["opus@high", "Opus 5.5 (High)"], ["opus@medium", "Opus 5.5 (Medium)"], ["sonnet@high", "Sonnet 5.5 (High)"]].map(([id, name]) => ({ id, name }));
  const home = {
    type: "setHome", mode: "chat", machine: "my-mac",
    folders: [],
    folderItems: [
      { path: "/Users/developer/Repos/agentix", name: "infra" },
      { path: "/Users/developer/Repos/notes", name: "notes" },
      { path: "linux-box:~", name: "linux-box" },
      { path: "linux-box:/home/w/work/hub", name: "hub (linux-box)" },
    ],
    selectedFolder: "/Users/developer/Repos/agentix",
    model: "gemini-4-neon-high", models: agy,
    engines: [
      { mode: "chat", name: "Antigravity", models: agy, model: "gemini-4-neon-high" },
      { mode: "claude", name: "Claude Code", models: claude, model: "opus@high" },
    ],
    active: [], sending: false, error: null, draft: "",
  };

  for (const scheme of ["light", "dark"]) {
    const page = await browser.newPage({ viewport: { width: 393, height: 852 }, colorScheme: scheme, deviceScaleFactor: 2 });
    const errors = [];
    page.on("pageerror", (e) => errors.push(e.message));
    await page.goto(`${baseUrl}/index.html?demo=home&platform=ios`, { waitUntil: "networkidle" });
    await page.evaluate(({ msg }) => {
      window.SwarmChat.receive({ type: "init", platform: "ios", phone: true, screenRadius: 62, keyboardOpen: false, keyboardOffset: 0 });
      window.SwarmChat.receive(msg);
    }, { msg: home });
    await page.waitForTimeout(300);
    // Keyboard down: the full panel rests at the bottom, evenly inset, with its large corners.
    const geo = () => page.evaluate(() => {
      const b = document.querySelector(".composer-box");
      const r = b.getBoundingClientRect();
      const f = document.querySelector(".composer-input");
      return {
        left: r.left, right: innerWidth - r.right, bottom: innerHeight - r.bottom, h: r.height,
        radius: parseFloat(getComputedStyle(b).borderTopLeftRadius), fieldRadius: parseFloat(getComputedStyle(f).borderTopLeftRadius),
        chips: [...document.querySelectorAll(".tool-chip")].filter((c) => !c.hidden && getComputedStyle(c).visibility === "visible").map((c) => c.textContent.trim()),
      };
    });
    const rest = await geo();
    assert(Math.abs(rest.left - 21) < 1 && Math.abs(rest.right - 21) < 1 && Math.abs(rest.bottom - 21) < 1 && rest.radius === 41 && rest.fieldRadius === 29,
      `the panel rests at the bottom, concentric with the 62 pt screen corners: ${JSON.stringify(rest)}`);
    assert(rest.chips.length === 2 && rest.chips[0].startsWith("Neon") && rest.chips[1] === "infra",
      `the model and location show without the keyboard: ${JSON.stringify(rest)}`);
    if (scheme === "light") await shot(page, "1-rest");

    // The keyboard comes up (in a browser the page lifts the panel; in the app the web view shrinks): one
    // transition, and the corners tighten.
    // The transition is stepped through its own timeline (paused and seeked), so the check sees the
    // curve the app animates and not how many frames a headless browser happens to paint in 300 ms.
    // Each step waits one frame, as the ResizeObserver keeps --dock-height in step before every paint.
    const frames = await page.evaluate(async () => {
      const box = document.querySelector(".composer-box");
      const frame = () => new Promise((r) => requestAnimationFrame(() => r()));
      document.querySelector(".composer-input").focus();
      window.SwarmChat.receive({ type: "viewport", keyboardOpen: true, keyboardOffset: 336, busyMs: 400 });
      const anims = document.getAnimations().filter((a) => a.playState === "running");
      anims.forEach((a) => a.pause());
      const duration = Math.max(0, ...anims.map((a) => a.effect.getComputedTiming().endTime));
      const out = [];
      for (let i = 0; i <= 12; i++) {
        anims.forEach((a) => { a.currentTime = duration * i / 12; });
        await frame();
        out.push(Math.round((innerHeight - box.getBoundingClientRect().bottom) * 10) / 10);
      }
      anims.forEach((a) => a.finish());
      await frame();
      return { out, n: anims.length, duration };
    });
    const steps = frames.out;
    const total = steps[steps.length - 1] - steps[0];
    const maxStep = Math.max(...steps.slice(1).map((h, i) => Math.abs(h - steps[i])));
    assert(frames.n > 0 && total > 300 && new Set(steps).size > 8 && maxStep < total * 0.45 && steps.every((h, i) => i === 0 || h >= steps[i - 1] - 0.5),
      `the panel rises with the keyboard in one transition: ${JSON.stringify({ total, maxStep, steps, n: frames.n, duration: frames.duration })}`);
    const up = await geo();
    assert(Math.abs(up.bottom - 342) < 1 && Math.abs(up.left - 6) < 1 && Math.abs(up.right - 6) < 1 && up.radius === 24 && up.fieldRadius === 12 && Math.abs(up.h - rest.h) < 1,
      `above the keyboard the panel reaches almost to the edges, with smaller corners: ${JSON.stringify({ up, rest })}`);
    await shot(page, `2-panel-${scheme}`);

    // The toolbar: everything inside the panel, nothing overlapping, names whole, the row close to the bottom edge.
    const tb = await page.evaluate(() => {
      const box = document.querySelector(".composer-box");
      const b = box.getBoundingClientRect();
      const els = [".plus-btn", "[data-picker='model']", "[data-picker='location']", ".voice-btn", ".send-btn", ".composer-input"]
        .map((q) => document.querySelector(q).getBoundingClientRect());
      const input = els[5];
      const field = document.querySelector(".composer-input");
      return { inside: els.every((r) => r.left >= b.left - 0.5 && r.right <= b.right + 0.5 && r.bottom <= b.bottom + 0.5),
        overlap: els.slice(0, 4).some((r, i) => r.right > els[i + 1].left + 0.5),
        cut: [...document.querySelectorAll(".chip-label")].some((l) => l.scrollWidth > l.clientWidth + 1),
        padL: input.left - b.left, padR: b.right - input.right, padTop: input.top - b.top, below: b.bottom - els[0].bottom,
        radius: [parseFloat(getComputedStyle(field).borderTopLeftRadius) + (input.left - b.left), parseFloat(getComputedStyle(box).borderTopLeftRadius)] };
    });
    assert(tb.inside && !tb.overlap && !tb.cut && Math.abs(tb.padL - tb.padR) < 1 && tb.below <= 12 && Math.abs(tb.radius[0] - tb.radius[1]) < 1 && Math.abs(tb.padTop - tb.padL) < 3,
      `the open panel's toolbar: ${JSON.stringify(tb)}`);
    // A long folder name ends in an ellipsis inside its chip and the model keeps its name.
    await page.evaluate((msg) => window.SwarmChat.receive(msg), Object.assign({}, home, {
      folderItems: home.folderItems.concat([{ path: "/Users/developer/Repos/research-environments", name: "research-environments" }]),
      selectedFolder: "/Users/developer/Repos/research-environments",
    }));
    await page.waitForTimeout(150);
    const long = await page.evaluate(() => {
      const r = (q) => document.querySelector(q).getBoundingClientRect();
      const label = document.querySelector("[data-picker='model'] .chip-label");
      const loc = document.querySelector("[data-picker='location'] .chip-label");
      return { modelWhole: label.scrollWidth <= label.clientWidth + 1, ellipsis: getComputedStyle(loc).textOverflow, locCut: loc.scrollWidth > loc.clientWidth,
        gap: r(".voice-btn").left - r("[data-picker='location']").right, locRight: r("[data-picker='location']").right, voiceLeft: r(".voice-btn").left };
    });
    assert(long.modelWhole && long.locCut && long.ellipsis === "ellipsis" && long.gap >= 0, `a long folder name: ${JSON.stringify(long)}`);
    await shot(page, `2-panel-long-${scheme}`);
    await page.evaluate((msg) => window.SwarmChat.receive(msg), home);
    await page.waitForTimeout(150);

    // A plain browser has no system menu: the pickers float above their chip, two levels.
    await page.click("[data-picker='model']");
    await page.waitForTimeout(300);
    const roots = await page.evaluate(() => [...document.querySelectorAll(".picker-row")].map((r) => r.textContent.trim()));
    assert(roots.length === 2 && roots[0].startsWith("Antigravity") && roots[1].startsWith("Claude Code"), `engines first: ${roots}`);
    await page.click(".picker-row[data-picker-page='chat']");
    await page.waitForTimeout(400);
    await page.click(".picker-row[data-pick-family='Gemini 4 Carbon']");
    await page.waitForTimeout(100);
    const picked = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "setModel").map((m) => m.model));
    assert(picked[picked.length - 1] === "gemini-4-carbon-high", `a family keeps the nearest effort: ${picked}`);
    // Another engine's model switches the engine first.
    await page.click("[data-picker-back]");
    await page.waitForTimeout(350);
    await page.click(".picker-row[data-picker-page='claude']");
    await page.waitForTimeout(350);
    await page.click(".picker-row[data-pick-family='Sonnet 5.5']");
    await page.waitForTimeout(100);
    const sent = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "setMode" || m.action === "setModel").slice(-2));
    assert(sent[0].action === "setMode" && sent[0].mode === "claude" && sent[1].model === "sonnet@high", `engine then model: ${JSON.stringify(sent)}`);
    // A tap outside closes the menu (and, the field losing focus, folds the panel).
    await page.mouse.click(196, 200);
    await page.waitForTimeout(250);
    assert(await page.evaluate(() => document.querySelector("[data-slot='picker-pop']").hidden), "a tap outside closes the menu");
    await page.click(".composer-input");
    await page.waitForTimeout(600);

    await page.click("[data-picker='location']");
    await page.waitForTimeout(400);
    await page.click(".picker-row[data-picker-page='linux-box']");
    await page.waitForTimeout(400);
    await page.click(".picker-row[data-pick-folder='linux-box:/home/w/work/hub']");
    await page.waitForTimeout(250);
    const loc = await page.evaluate(() => ({
      folder: (window.__swarmSent || []).filter((m) => m.action === "setFolder").pop(),
      picker: !document.querySelector("[data-slot='picker-pop']").hidden,
      chip: document.querySelector("[data-picker='location']").textContent.trim(),
    }));
    assert(loc.folder && loc.folder.folder === "linux-box:/home/w/work/hub" && !loc.picker && loc.chip === "hub", `folder pick: ${JSON.stringify(loc)}`);
    // The keyboard goes down: back to the bottom through the same transition.
    await page.evaluate(() => {
      document.querySelector(".composer-input").blur();
      window.SwarmChat.receive({ type: "viewport", keyboardOpen: false, keyboardOffset: 0, busyMs: 400 });
    });
    await page.waitForTimeout(120);
    const mid = (await geo()).bottom;
    await page.waitForTimeout(600);
    const down = await geo();
    assert(mid > 20 && mid < 340 && Math.abs(down.bottom - 21) < 1 && down.radius === 41, `the panel settles back at the bottom: ${JSON.stringify({ mid, down })}`);
    assert(errors.length === 0, `panel errors: ${errors}`);
    await page.close();
  }

  // iPad and Mac in a browser: the same floating menu; the panel keeps its size.
  for (const c of [{ name: "ipad", platform: "ios", width: 1024, height: 1366 }, { name: "mac", platform: "mac", width: 1100, height: 760 }]) {
    const page = await browser.newPage({ viewport: { width: c.width, height: c.height }, deviceScaleFactor: 2 });
    await page.goto(`${baseUrl}/index.html?demo=home&platform=${c.platform}`, { waitUntil: "networkidle" });
    await page.evaluate((msg) => window.SwarmChat.receive(msg), home);
    await page.waitForTimeout(300);
    const boxH = await page.evaluate(() => document.querySelector(".composer-box").getBoundingClientRect().height);
    await page.click("[data-picker='model']");
    await page.waitForTimeout(350);
    const pop = await page.evaluate(() => {
      const p = document.querySelector("[data-slot='picker-pop']");
      const r = p.getBoundingClientRect();
      const box = document.querySelector(".composer-box").getBoundingClientRect();
      const chip = document.querySelector("[data-picker='model']").getBoundingClientRect();
      return { shown: !p.hidden, bottom: r.bottom, boxTop: box.top, boxH: box.height, left: r.left, chipLeft: chip.left, rows: p.querySelectorAll(".picker-row").length };
    });
    assert(pop.shown && pop.bottom <= pop.boxTop && Math.abs(pop.boxH - boxH) < 1 && Math.abs(pop.left - (pop.chipLeft - 6)) < 2 && pop.rows === 2,
      `${c.name}: the model picker floats above its chip: ${JSON.stringify(pop)}`);
    await shot(page, `8-pop-${c.name}-root`);
    await page.click(".picker-row[data-picker-page='claude']");
    await page.waitForTimeout(350);
    assert(await page.locator("[data-slot='picker-pop'] [data-picker-back]").isVisible(), `${c.name}: the second level has a back button`);
    await shot(page, `8-pop-${c.name}-claude`);
    await page.click(".picker-row[data-pick-family='Sonnet 5.5']");
    await page.waitForTimeout(300);
    await page.click("[data-picker='location']");
    await page.waitForTimeout(350);
    await shot(page, `8-pop-${c.name}-location`);
    await page.mouse.click(c.width / 2, 80);
    await page.waitForTimeout(250);
    assert(await page.evaluate(() => document.querySelector("[data-slot='picker-pop']").hidden), `${c.name}: a tap outside closes the menu`);
    await page.close();
  }

  // In the app the pickers are the system's menu on every platform: engine submenus with effort and model sections.
  for (const c of [{ platform: "mac", width: 1100, height: 760 }, { platform: "ios", width: 393, height: 852, phone: true }]) {
    const page = await browser.newPage({ viewport: { width: c.width, height: c.height } });
    await page.addInitScript(() => {
      window.__nativePosts = [];
      window.webkit = { messageHandlers: { swarm: { postMessage(m) { window.__nativePosts.push(m); } } } };
    });
    await page.goto(`${baseUrl}/index.html?demo=home&platform=${c.platform}`, { waitUntil: "networkidle" });
    await page.evaluate(({ msg, c }) => {
      if (c.phone) window.SwarmChat.receive({ type: "init", platform: "ios", phone: true, keyboardOpen: false, keyboardOffset: 0 });
      window.SwarmChat.receive(msg);
    }, { msg: home, c });
    await page.waitForTimeout(250);
    if (c.phone) { await page.click(".composer-input"); await page.waitForTimeout(600); }
    await page.click("[data-picker='model']");
    await page.waitForTimeout(100);
    const menu = await page.evaluate(() => window.__nativePosts.filter((m) => m.action === "menu").pop());
    const agy = menu && menu.items[0];
    assert(menu && menu.menu === "picker" && menu.items.length === 2 && agy.title === "Antigravity" && agy.children.length === 2 &&
      agy.children[0].children.find((r) => r.checked).title === "High" && agy.children[1].children[0].checked,
      `the model picker is a native menu: ${JSON.stringify(menu)}`);
    assert(!(await page.locator("[data-slot='picker-pop']").isVisible()), "no web menu next to the native one");
    const sonnet = menu.items[1].children.flatMap((sec) => sec.children).find((r) => r.title === "Sonnet 5.5");
    await page.evaluate((id) => window.SwarmChat.receive({ type: "command", name: "menuPick", payload: { menu: "picker", id } }), sonnet.id);
    await page.waitForTimeout(100);
    const picked = await page.evaluate(() => window.__nativePosts.filter((m) => m.action === "setMode" || m.action === "setModel").map((m) => m.mode || m.model));
    assert(picked.join() === "claude,sonnet@high", `picking from the native menu: ${picked}`);
    await page.click("[data-picker='location']");
    await page.waitForTimeout(100);
    const loc = await page.evaluate(() => window.__nativePosts.filter((m) => m.action === "menu").pop());
    const hub = loc.items.find((d) => d.title === "linux-box").children.find((f) => f.title.startsWith("hub"));
    await page.evaluate((id) => window.SwarmChat.receive({ type: "command", name: "menuPick", payload: { menu: "picker", id } }), hub.id);
    await page.waitForTimeout(100);
    const folder = await page.evaluate(() => window.__nativePosts.filter((m) => m.action === "setFolder").pop());
    assert(folder && folder.folder === "linux-box:/home/w/work/hub", `folder from the native menu: ${JSON.stringify(folder)}`);
    await page.close();
  }

  // A chat: the target is "@name " in the draft, and the send goes to that member without the tag.
  const page = await browser.newPage({ viewport: { width: 393, height: 852 }, deviceScaleFactor: 2 });
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
  await page.evaluate(() => window.SwarmChat.receive({ type: "init", platform: "ios", phone: true, keyboardOpen: false, keyboardOffset: 0 }));
  await page.waitForTimeout(300);
  const draft = await page.evaluate(() => document.querySelector(".composer-input").textContent);
  assert(draft.startsWith("@ui-researcher "), `the target is written into the draft: ${JSON.stringify(draft)}`);
  await page.click(".composer-input");
  await page.keyboard.press("End");
  await page.keyboard.type("check the iPad width");
  await page.waitForTimeout(100);
  await shot(page, "7-chat-target");
  await page.click(".send-btn");
  await page.waitForTimeout(150);
  const send = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "send").pop());
  assert(send && send.targetId === "conv-worker-ui" && send.text === "check the iPad width", `send to the tagged member: ${JSON.stringify(send)}`);
  await page.close();
  console.log("composer panel test: PASSED");
}

async function runComposerGeometryTest(browser, baseUrl) {
  const cases = [
    { name: "mac", platform: "mac", width: 980, height: 820 },
    { name: "iphone", platform: "ios", width: 393, height: 852 },
    { name: "ipad-pane", platform: "ios", width: 360, height: 900 },
    { name: "ipad", platform: "ios", width: 820, height: 1180 },
  ];
  for (const c of cases) {
    for (const withTarget of [true, false]) {
      const page = await browser.newPage({ viewport: { width: c.width, height: c.height }, deviceScaleFactor: 2 });
      await page.goto(`${baseUrl}/index.html?demo=chat&platform=${c.platform}`, { waitUntil: "networkidle" });
      if (!withTarget) await page.evaluate(() => window.SwarmChat.receive({ type: "command", name: "setTarget", payload: null }));
      await page.waitForTimeout(200);
      const m = await page.evaluate(() => {
        const box = (sel) => {
          const e = document.querySelector(sel);
          if (!e) return null;
          const r = e.getBoundingClientRect();
          return r.width && r.height ? { top: r.top, bottom: r.bottom, h: r.height, w: r.width, cy: r.top + r.height / 2 } : null;
        };
        const overhang = [...document.querySelectorAll(".glass")].filter((e) => {
          const a = getComputedStyle(e, "::after");
          return a.content !== "none" && a.position === "absolute" && [a.top, a.left].some((v) => parseFloat(v) < 0);
        }).map((e) => e.className);
        const input = document.querySelector(".composer-input");
        return {
          plus: box(".plus-btn"), box: box(".composer-box"), send: box(".send-btn"), input: box(".composer-input"),
          placeholderClipped: input.scrollWidth > input.clientWidth + 1,
          overhang,
        };
      });
      const tag = `${c.name}${withTarget ? " (target)" : ""}`;
      const near = (a, b, what) => assert(Math.abs(a - b) <= 0.5, `${tag}: ${what} (${a} vs ${b})`);
      near(m.send.cy, m.plus.cy, "send and + share a centre line");
      assert(m.input.bottom <= m.plus.top + 0.5, `${tag}: the toolbar sits under the text field`);
      assert(Math.abs(m.plus.w - m.plus.h) < 0.5, `${tag}: + is round`);
      assert(m.overhang.length === 0, `${tag}: glass with an overhanging ::after: ${m.overhang.join(", ")}`);
      await page.close();
    }
  }
  console.log("composer geometry: ALL PASSED");
}

// Mobile & desktop Markdown table regression suite: reproduces the 3-col skill table
// (`技能名 | 说明 | 文件` with kebab-case `code` names and long filenames), narrow 2-col
// tables, pure-Chinese prose columns, and long unbroken paths across iPhone (393px / 360px)
// and Mac (980px), in light and dark mode.
const MOBILE_TABLE_MD = [
  "`~/.gemini/antigravity-cli/builtin/skills` 里共有 **15 个内置技能**：",
  "",
  "### 平台指南与配置管理",
  "",
  "| 技能名 | 说明 | 文件 |",
  "|---|---|---|",
  "| `antigravity-guide` | Antigravity 平台（CLI / IDE / 2.0 / SDK / 快捷键 / 自定义体系）综合指南与文档索引 | `antigravity_guide/SKILL.md` |",
  "| `agy-customizations` | Antigravity 自定义系统参考（skills、rules、plugins、hooks、MCP 的发现机制、优先级与编写指南） | `agy-customizations/SKILL.md` |",
  "| `env-task-brainstorm` | 从基准数据集与代码仓库设计长程可迭代任务与自动评分方案 | `env-task-brainstorm/SKILL.md` |",
  "",
  "### 窄两列对照",
  "",
  "| 项目 | 状态 |",
  "|---|---|",
  "| 后端 | 正常 |",
  "| 前端 | 正常 |",
  "",
  "### 纯中文说明与长路径",
  "",
  "| 标识 | 说明 | 路径 |",
  "|---|---|---|",
  "| `calendar-mcp` | 这是一段纯中文没有空格也没有英文单词的较长说明文字用来验证窄屏下不会挤压成单字竖排 | `/Users/developer/Projects/agentix/apps/swarm/ios/Swarm/ChatWebHost.swift` |",
].join("\n");

async function runMobileTableTest(browser, baseUrl, outDir) {
  fs.mkdirSync(outDir, { recursive: true });
  const errors = [];
  const cases = [
    { name: "table-iphone-light", platform: "ios", width: 393, height: 852, scheme: "light", narrow: true, scrolledShot: "table-iphone-light-scrolled" },
    { name: "table-iphone-dark", platform: "ios", width: 393, height: 852, scheme: "dark", narrow: true },
    { name: "table-iphone360-light", platform: "ios", width: 360, height: 780, scheme: "light", narrow: true },
    { name: "table-mac-light", platform: "mac", width: 980, height: 820, scheme: "light", narrow: false },
    { name: "table-mac-dark", platform: "mac", width: 980, height: 820, scheme: "dark", narrow: false },
  ];

  for (const c of cases) {
    const page = await browser.newPage({
      viewport: { width: c.width, height: c.height },
      colorScheme: c.scheme,
      deviceScaleFactor: 2,
    });
    page.on("pageerror", (e) => errors.push(`${c.name}: pageerror ${e.message}`));
    page.on("console", (m) => { if (m.type() === "error") errors.push(`${c.name}: console.error ${m.text()}`); });

    await page.goto(`${baseUrl}/index.html?demo=chat&platform=${c.platform}`, { waitUntil: "networkidle" });
    await page.waitForTimeout(180);
    await page.evaluate((text) => {
      window.SwarmChat.receive({
        type: "setSession",
        sessionId: "mobile-table-regression",
        state: "idle",
        working: false,
        hasOlder: false,
        items: [
          { id: "u1", ord: 1, kind: "user", ts: 1763709990, text: "~/.gemini/antigravity-cli/builtin/skills 这里面有什么技能" },
          { id: "a1", ord: 2, kind: "agent", ts: 1763709995, text },
        ],
      });
    }, MOBILE_TABLE_MD);
    await page.waitForTimeout(200);
    await page.evaluate(() => document.fonts.ready);
    await page.evaluate(() => window.scrollTo(0, 0));
    await page.waitForTimeout(100);

    const m = await page.evaluate(() => {
      const wraps = [...document.querySelectorAll(".md-table-wrap")];
      const measure = (wrap) => {
        const ths = [...wrap.querySelectorAll("th")];
        const firstRowTds = [...wrap.querySelectorAll("tbody tr:first-child td")];
        const allTds = [...wrap.querySelectorAll("td")];
        const maxScroll = Math.max(0, wrap.scrollWidth - wrap.clientWidth);
        wrap.scrollLeft = maxScroll;
        const lastTd = firstRowTds[firstRowTds.length - 1];
        const lastVisibleAtEnd = lastTd.getBoundingClientRect().right <= wrap.getBoundingClientRect().right + 2;
        const firstSticky = getComputedStyle(firstRowTds[0]).position === "sticky";
        wrap.scrollLeft = 0;
        return {
          clientW: wrap.clientWidth,
          scrollW: wrap.scrollWidth,
          overflow: wrap.scrollWidth - wrap.clientWidth,
          thHeights: ths.map((e) => Math.round(e.getBoundingClientRect().height)),
          colWidths: firstRowTds.map((e) => Math.round(e.getBoundingClientRect().width)),
          colHeights: firstRowTds.map((e) => Math.round(e.getBoundingClientRect().height)),
          maxCellOverflow: Math.max(0, ...allTds.map((e) => Math.max(0, e.scrollWidth - e.clientWidth))),
          lastVisibleAtEnd,
          firstSticky,
        };
      };
      return {
        pageOverflow: document.documentElement.scrollWidth - window.innerWidth,
        tables: wraps.map(measure),
      };
    });

    const shotFile = path.join(outDir, `${c.name}.png`);
    await page.screenshot({ path: shotFile });
    console.log("wrote", shotFile, JSON.stringify(m));

    if (c.scrolledShot) {
      await page.evaluate(() => {
        const w = document.querySelector(".md-table-wrap");
        w.scrollLeft = w.scrollWidth - w.clientWidth;
      });
      await page.waitForTimeout(80);
      const sFile = path.join(outDir, `${c.scrolledShot}.png`);
      await page.screenshot({ path: sFile });
      console.log("wrote", sFile);
    }

    assert(m.pageOverflow <= 0, `${c.name}: page overflows horizontally by ${m.pageOverflow}px`);
    assert(m.tables.length === 3, `${c.name}: expected 3 tables, got ${m.tables.length}`);

    const [skills, short2, cnPath] = m.tables;
    // Table 1: 技能名 | 说明 | 文件
    assert(Math.max(...skills.thHeights) <= 44, `${c.name}: skills headers wrapped vertically (${skills.thHeights})`);
    assert(skills.colWidths[0] >= 130, `${c.name}: skills col 1 squeezed (${skills.colWidths[0]}px)`);
    assert(skills.colWidths[1] >= 180, `${c.name}: skills col 2 squeezed (${skills.colWidths[1]}px)`);
    assert(skills.colWidths[2] >= 160, `${c.name}: skills col 3 squeezed (${skills.colWidths[2]}px)`);
    assert(Math.max(...skills.colHeights) <= 130, `${c.name}: skills row stretched vertically (${skills.colHeights})`);
    assert(skills.maxCellOverflow <= 1, `${c.name}: skills cell content overflows (${skills.maxCellOverflow}px)`);
    assert(skills.lastVisibleAtEnd, `${c.name}: skills col 3 clipped even after scrolling right`);
    if (c.narrow) {
      assert(!skills.firstSticky, `${c.name}: narrow mobile table should not pin col 1 sticky`);
      assert(skills.overflow > 40, `${c.name}: wide 3-col skills table should scroll horizontally on mobile (overflow=${skills.overflow})`);
      assert(skills.colWidths[1] <= 265, `${c.name}: skills description col should wrap cleanly on mobile (${skills.colWidths[1]}px)`);
    } else {
      assert(skills.overflow <= 0, `${c.name}: 3-col skills table should fit desktop without scroll (overflow=${skills.overflow})`);
    }

    // Table 2: narrow 2-col table fills 100% with zero horizontal scroll
    assert(short2.overflow <= 0, `${c.name}: short 2-col table should not scroll (overflow=${short2.overflow})`);
    assert(short2.colWidths[0] + short2.colWidths[1] >= short2.clientW - 2, `${c.name}: short 2-col table fills card width`);

    // Table 3: pure-Chinese prose + long unbroken path
    assert(Math.max(...cnPath.thHeights) <= 44, `${c.name}: cnPath headers wrapped vertically (${cnPath.thHeights})`);
    assert(cnPath.colWidths[0] >= 100, `${c.name}: cnPath col 1 squeezed (${cnPath.colWidths[0]}px)`);
    assert(cnPath.colWidths[1] >= 180, `${c.name}: cnPath pure-Chinese col 2 squeezed (${cnPath.colWidths[1]}px)`);
    assert(cnPath.colWidths[2] <= (c.narrow ? 265 : 360), `${c.name}: cnPath long path col 3 capped (${cnPath.colWidths[2]}px)`);
    assert(cnPath.maxCellOverflow <= 1, `${c.name}: cnPath cell content overflows (${cnPath.maxCellOverflow}px)`);
    assert(cnPath.lastVisibleAtEnd, `${c.name}: cnPath col 3 reachable on scroll`);

    await page.close();
  }

  assert(errors.length === 0, `Mobile table test errors:\n${errors.join("\n")}`);
  console.log("mobile table regression: ALL PASSED");
}

async function runRichArtifactsTest(browser, baseUrl, outDir) {
  fs.mkdirSync(outDir, { recursive: true });
  const errors = [];

  const WIDGET_HTML = `<!DOCTYPE html>
<html>
<head>
  <script src="https://www.gstatic.com/antigravity/web/dev/tailwindcss.min.js"></script>
</head>
<body class="bg-transparent text-[var(--foreground)] p-0 m-0">
  <div id="wrap" style="padding:12px 14px;border-radius:12px;border:1px solid var(--card-border);background:var(--card);">
    <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;margin-bottom:10px;">
      <strong style="font-size:14px;">Token Throughput</strong>
      <span id="theme-readout" style="font-size:12px;color:var(--muted-foreground);">light</span>
    </div>
    <div style="display:flex;align-items:center;gap:10px;margin-bottom:10px;">
      <input id="workers" type="range" min="1" max="16" value="8" style="flex:1;accent-color:var(--primary);">
      <span id="val" style="font-family:ui-monospace,monospace;font-size:12px;">8 workers</span>
    </div>
    <canvas id="c" width="300" height="80" style="width:100%;height:80px;display:block;border-radius:8px;"></canvas>
  </div>
  <script>
    window.__themeEvents = 0;
    window.__stateToken = "alive-42";
    const slider = document.getElementById("workers");
    const val = document.getElementById("val");
    const readout = document.getElementById("theme-readout");
    const canvas = document.getElementById("c");
    const ctx = canvas.getContext("2d");
    function draw() {
      const isLight = document.documentElement.classList.contains("light");
      const cs = getComputedStyle(document.documentElement);
      readout.textContent = (isLight ? "light" : "dark") + " / " + window.__themeEvents;
      ctx.clearRect(0, 0, canvas.width, canvas.height);
      const bars = Number(slider.value);
      const col1 = cs.getPropertyValue("--chart-1").trim() || "#007aff";
      const col2 = cs.getPropertyValue("--chart-2").trim() || "#34c759";
      for (let i = 0; i < bars; i++) {
        ctx.fillStyle = i % 2 === 0 ? col1 : col2;
        const h = 18 + ((i * 17) % 52);
        const w = Math.max(6, (canvas.width - 16) / bars - 4);
        ctx.fillRect(8 + i * (w + 4), canvas.height - h - 6, w, h);
      }
    }
    slider.addEventListener("input", () => { val.textContent = slider.value + " workers"; draw(); });
    window.addEventListener("themechange", () => { window.__themeEvents += 1; draw(); });
    draw();
  </script>
</body>
</html>`;

  const TALL_WIDGET_HTML = `<!DOCTYPE html><html><head></head><body><div style="height:1250px;padding:16px;background:var(--card);color:var(--foreground);">Tall widget content</div></body></html>`;

  const RICH_MD = [
    "## Rich Markdown & Generative UI",
    "",
    "> [!NOTE]",
    "> Standard note with `inline` code and **emphasis**.",
    "",
    "> [!TIP]",
    "> Use [implementation_plan.md](file:///Users/developer/.gemini/antigravity-cli/brain/conv-rich/implementation_plan.md) or inspect [app.js](file:///Users/developer/repo/apps/swarm/ios/Swarm/Web/app.js#L10-L25) and [Board #42](sidecar://swarm/swarm_board/42?channel=ui).",
    "",
    "> [!IMPORTANT]",
    "> Essential requirement for offline rendering.",
    "",
    "> [!WARNING]",
    "> Check scroll anchoring when embeds resize.",
    "",
    "> [!CAUTION]",
    "> Blocked link: [bad](javascript:alert(1)).",
    "",
    "![Architecture](/Users/developer/.gemini/antigravity-cli/brain/conv-rich/arch.png)",
    "",
    "```mermaid",
    "flowchart LR",
    "  A[Coordinator] --> B[web-eng]",
    "  A --> C[swift-eng]",
    "  A --> D[backend-eng]",
    "```",
    "",
    "```mermaid",
    "sequenceDiagram",
    "  participant W as WebView",
    "  participant S as Swift",
    "  W->>S: openArtifact",
    "  S-->>W: setArtifact",
    "```",
    "",
    "```mermaid",
    "stateDiagram-v2",
    "  [*] --> Draft",
    "  Draft --> Review",
    "  Review --> Approved",
    "```",
    "",
    "```mermaid",
    "classDiagram",
    "  class Artifact {",
    "    +String name",
    "    +Bool requestFeedback",
    "  }",
    "```",
    "",
    "```mermaid",
    "erDiagram",
    "  SESSION ||--o{ ARTIFACT : produces",
    "```",
    "",
    "```mermaid",
    "xychart-beta",
    "  title \"Latency\"",
    "  x-axis [B76, B77, B78, B79]",
    "  y-axis \"ms\" 0 --> 100",
    "  bar [62, 48, 34, 22]",
    "```",
    "",
    "```mermaid",
    "this is not valid mermaid syntax ???",
    "```",
    "",
    "````carousel",
    "### Slide 1",
    "![Diagram](file:///Users/developer/.gemini/antigravity-cli/brain/conv-rich/diagram.png)",
    "<!-- slide -->",
    "### Slide 2",
    "```js",
    "const ok = true;",
    "```",
    "<!-- slide -->",
    "### Slide 3",
    "| Platform | Width | Status |",
    "| --- | --- | --- |",
    "| Mac | 980px | Ready |",
    "| iPhone | 393px | Ready |",
    "````",
    "",
    '<agent-embed src="file:///Users/developer/.gemini/antigravity-cli/brain/conv-rich/widget.html"></agent-embed>',
    "",
    '<agent-embed src="file:///Users/developer/.gemini/antigravity-cli/brain/conv-rich/tall.html"></agent-embed>',
    "",
    '<agent-embed src="file:///Users/developer/.gemini/antigravity-cli/brain/other-conv/evil.html"></agent-embed>',
  ].join("\n");

  const ARTIFACT_MD = [
    "# Implementation Plan",
    "",
    "> [!IMPORTANT]",
    "> Offline Mermaid, Alerts, Carousel, and wide tables render natively in Artifact Host mode.",
    "",
    "```mermaid",
    "graph TD",
    "  A[Chat Transcript] --> B[Artifact Card]",
    "  B --> C[ArtifactWebHost]",
    "```",
    "",
    "| Surface | Mode | Scroll | Theme |",
    "| --- | --- | --- | --- |",
    "| Mac Catalyst | Right Pane Level 2 | Document | Auto / Live |",
    "| iPhone | PhoneCoverHost | Document | Auto / Live |",
  ].join("\n");

  for (const cfg of [
    { name: "mac", platform: "mac", width: 980, height: 820 },
    { name: "iphone", platform: "ios", width: 393, height: 852 },
  ]) {
    for (const scheme of ["light", "dark"]) {
      const page = await webkitPage(browser, {
        viewport: { width: cfg.width, height: cfg.height },
        colorScheme: scheme,
        deviceScaleFactor: 2,
      });
      // Enforce 100% offline execution (block all external network requests including gstatic/CDN).
      await page.route("**/*", (route) => {
        const u = route.request().url();
        if (u.startsWith("http://127.0.0.1") || u.startsWith("data:") || u.startsWith("about:") || u.startsWith("blob:")) {
          route.continue();
        } else {
          route.abort();
        }
      });
      page.on("pageerror", (e) => errors.push(`rich-${cfg.name}-${scheme}: pageerror ${e.message}`));
      page.on("console", (m) => {
        if (m.type() === "error" && !/ERR_FAILED|net::ERR_FAILED/.test(m.text())) {
          errors.push(`rich-${cfg.name}-${scheme}: console.error ${m.text()}`);
        }
      });

      await page.goto(`${baseUrl}/index.html?demo=none&platform=${cfg.platform}`, { waitUntil: "networkidle" });
      await page.evaluate(({ widgetHtml, tallHtml, richMd }) => {
        window.__swarmEmbedContent = {
          "widget.html": widgetHtml,
          "tall.html": tallHtml,
        };
        window.SwarmChat.receive({
          type: "setSession",
          sessionId: "conv-rich",
          title: "Rich Artifacts",
          state: "idle",
          working: false,
          readOnly: false,
          artifacts: [
            {
              id: "implementation_plan.md",
              name: "implementation_plan.md",
              relPath: "implementation_plan.md",
              kind: "markdown",
              userFacing: true,
              requestFeedback: true,
              approved: false,
              url: "/v1/sessions/conv-rich/brain/implementation_plan.md",
            },
            {
              id: "widget.html",
              name: "widget.html",
              relPath: "widget.html",
              kind: "html",
              userFacing: true,
              requestFeedback: false,
              approved: false,
              url: "/v1/sessions/conv-rich/brain/widget.html",
            },
          ],
          items: [
            { id: "u1", ord: 1, kind: "user", text: "Show the plan and interactive chart" },
            {
              id: "t1",
              ord: 2,
              kind: "tool",
              tool: {
                name: "write_file",
                status: "done",
                done: "Created implementation_plan.md",
                artifact: {
                  name: "implementation_plan.md",
                  relPath: "implementation_plan.md",
                  kind: "markdown",
                  userFacing: true,
                  requestFeedback: true,
                  url: "/v1/sessions/conv-rich/brain/implementation_plan.md",
                },
              },
            },
            {
              id: "t2",
              ord: 3,
              kind: "tool",
              tool: {
                name: "write_file",
                status: "done",
                done: "Created widget.html",
                args: JSON.stringify({
                  Path: "/Users/developer/.gemini/antigravity-cli/brain/conv-rich/widget.html",
                  ArtifactMetadata: { UserFacing: true, RequestFeedback: false, Summary: "Widget" },
                }),
              },
            },
            { id: "a1", ord: 4, kind: "agent", text: richMd },
          ],
        });
      }, { widgetHtml: WIDGET_HTML, tallHtml: TALL_WIDGET_HTML, richMd: RICH_MD });

      // Wait for offline Mermaid lazy load + SVG render + iframe ResizeObserver height sync
      await page.waitForFunction(() => {
        const rendered = document.querySelectorAll(".md-mermaid.is-rendered svg").length;
        const frames = Array.from(document.querySelectorAll("iframe.agent-embed-frame"));
        const sized = frames.length === 2 && frames.every((f) => parseFloat(f.style.height || "0") >= 48);
        return rendered === 6 && sized;
      }, null, { timeout: 12000 });
      await page.waitForTimeout(200);

      const audit = await page.evaluate(() => {
        const overflow = document.documentElement.scrollWidth > window.innerWidth + 1;
        const alerts = ["note", "tip", "important", "warning", "caution"].map(
          (k) => document.querySelectorAll(`.md-alert-${k}`).length
        );
        const mermaidSvgs = Array.from(document.querySelectorAll(".md-mermaid.is-rendered svg")).map((svg) => {
          const r = svg.getBoundingClientRect();
          return { w: Math.round(r.width), h: Math.round(r.height) };
        });
        const mermaidFallbacks = document.querySelectorAll(".md-mermaid:not(.is-rendered) .md-mermaid-fallback").length;
        const strayMermaid = Array.from(document.body.children).filter((el) => /^d?swarm-mmd-/.test(el.id)).length;
        const carousel = document.querySelector(".md-carousel");
        const carouselPos = carousel ? getComputedStyle(carousel).position : "";
        const slideCount = document.querySelectorAll(".md-carousel-slide").length;
        const brainImgs = Array.from(document.querySelectorAll("img[data-md-img]")).map((im) => im.getAttribute("src"));
        const artifactCards = Array.from(document.querySelectorAll(".artifact-card")).map((c) => ({
          name: c.querySelector(".artifact-card-name")?.textContent || "",
          hasReview: Boolean(c.querySelector(".artifact-card-review")),
          text: c.textContent || "",
        }));
        const embeds = Array.from(document.querySelectorAll(".agent-embed")).map((w) => {
          const f = w.querySelector("iframe");
          return {
            path: w.dataset.embedPath,
            sandbox: f?.getAttribute("sandbox") || "",
            height: parseFloat(f?.style.height || "0"),
            scrolling: f?.getAttribute("scrolling") || "",
            hasCsp: (f?.srcdoc || "").includes("https://www.gstatic.com/antigravity/web/dev/tailwindcss.min.js"),
            hasVars: (f?.srcdoc || "").includes("--chart-6"),
          };
        });
        const badLinks = document.querySelectorAll('a[href^="javascript:"]').length;
        return { overflow, alerts, mermaidSvgs, mermaidFallbacks, strayMermaid, carouselPos, slideCount, brainImgs, artifactCards, embeds, badLinks };
      });

      assert(!audit.overflow, `rich-${cfg.name}-${scheme}: horizontal overflow`);
      assert(audit.alerts.every((n) => n === 1), `rich-${cfg.name}-${scheme}: alerts=${JSON.stringify(audit.alerts)}`);
      assert(audit.mermaidSvgs.length === 6, `rich-${cfg.name}-${scheme}: expected 6 rendered mermaid svgs, got ${audit.mermaidSvgs.length}`);
      assert(audit.mermaidSvgs.every((s) => s.w > 20 && s.h > 20), `rich-${cfg.name}-${scheme}: zero-size mermaid svg ${JSON.stringify(audit.mermaidSvgs)}`);
      assert(audit.mermaidFallbacks === 1, `rich-${cfg.name}-${scheme}: expected 1 invalid mermaid fallback`);
      assert(audit.strayMermaid === 0, `rich-${cfg.name}-${scheme}: stray mermaid nodes on body`);
      assert(audit.carouselPos === "relative", `rich-${cfg.name}-${scheme}: carousel position=${audit.carouselPos}`);
      assert(audit.slideCount === 3, `rich-${cfg.name}-${scheme}: slideCount=${audit.slideCount}`);
      assert(
        audit.brainImgs.includes("swarm://api/v1/sessions/conv-rich/brain/arch.png") &&
        audit.brainImgs.includes("swarm://api/v1/sessions/conv-rich/brain/diagram.png"),
        `rich-${cfg.name}-${scheme}: brainImgs=${JSON.stringify(audit.brainImgs)}`
      );
      assert(audit.artifactCards.length === 2, `rich-${cfg.name}-${scheme}: expected 2 artifact cards, got ${audit.artifactCards.length}`);
      assert(audit.artifactCards[0].name === "implementation_plan.md" && audit.artifactCards[0].hasReview, "plan card should show Review");
      assert(audit.artifactCards[1].name === "widget.html" && !audit.artifactCards[1].hasReview, "widget card should not show Review");
      assert(audit.artifactCards.every((c) => !/[·|｜]/.test(c.text)), "artifact card must not use forbidden separators");
      assert(audit.embeds.length === 2, `rich-${cfg.name}-${scheme}: expected 2 valid embeds (cross-session evil.html blocked), got ${audit.embeds.length}`);
      assert(audit.embeds.every((e) => e.sandbox === "allow-scripts" && e.hasCsp && e.hasVars), `embed sandbox/csp/vars invalid: ${JSON.stringify(audit.embeds)}`);
      assert(audit.embeds[0].height >= 80 && audit.embeds[0].height <= 450, `compact widget height unexpected: ${audit.embeds[0].height}`);
      assert(audit.embeds[1].height === 800 && audit.embeds[1].scrolling === "auto", `tall widget must cap at 800px with scrolling=auto: ${JSON.stringify(audit.embeds[1])}`);
      assert(audit.badLinks === 0, "javascript: link must be stripped");

      // Test interactive clicks + bridge messages + live approval patch + carousel nav + theme sync
      if (cfg.name === "mac" && scheme === "light") {
        await page.evaluate(() => {
          window.__swarmSent = [];
          document.querySelector(".artifact-card").click();
          document.querySelector("a.md-link-artifact").click();
          document.querySelector("a.md-link-file").click();
          document.querySelector("a.md-link-swarm").click();
          document.querySelector(".agent-embed .embed-expand-btn").click();
          document.querySelector("img[data-md-img]").click();
          document.querySelector('.md-carousel [data-carousel-dir="1"]').click();
        });
        // The picked slide stays current through the glide (it used to fall back to 0 for its first half).
        const glideIdx = await page.evaluate(() => new Promise((done) => {
          const seen = [];
          const t0 = performance.now();
          const tick = () => {
            seen.push(document.querySelector(".md-carousel").dataset.carouselIdx);
            if (performance.now() - t0 < 350) requestAnimationFrame(tick); else done(seen);
          };
          tick();
        }));
        assert(glideIdx.every((i) => i === "1"), `the carousel's index stays on the picked slide while it glides: ${glideIdx.join(",")}`);

        const sent = await page.evaluate(() => window.__swarmSent);
        assert(sent.some((m) => m.action === "openArtifact" && m.sessionId === "conv-rich" && m.relPath === "implementation_plan.md"), "artifact card bridge");
        assert(sent.some((m) => m.action === "openFileLink" && m.path.endsWith("app.js") && m.lineStart === 10 && m.lineEnd === 25), "file link bridge");
        assert(sent.some((m) => m.action === "openSwarmPane" && m.target === "board" && m.seq === 42 && m.channel === "ui"), "swarm sidecar bridge");
        assert(sent.some((m) => m.action === "openArtifact" && m.relPath === "widget.html"), "embed expand bridge");
        assert(sent.some((m) => m.action === "previewImage" && m.urls.some((u) => u.includes("arch.png"))), "brain image preview bridge");

        const carouselIdx = await page.evaluate(() => document.querySelector(".md-carousel")?.dataset.carouselIdx);
        assert(carouselIdx === "1", `carousel should advance to slide 1, got ${carouselIdx}`);

        // Approve artifact via patch -> Review disappears immediately
        await page.evaluate(() => {
          window.SwarmChat.receive({
            type: "patch",
            sessionId: "conv-rich",
            artifacts: [
              { id: "implementation_plan.md", name: "implementation_plan.md", relPath: "implementation_plan.md", kind: "markdown", userFacing: true, requestFeedback: true, approved: true },
            ],
          });
        });
        await page.waitForFunction(() => !document.querySelector(".artifact-card .artifact-card-review"), null, { timeout: 4000 });

        // Live theme switch -> Mermaid re-renders in dark mode
        await page.evaluate(() => window.SwarmChat.setTheme("dark"));
        await page.waitForFunction(() =>
          Array.from(document.querySelectorAll(".md-mermaid.is-rendered")).every((el) => el.dataset.mermaidTheme === "dark"),
          null,
          { timeout: 8000 }
        );
        await page.evaluate(() => window.SwarmChat.setTheme("light"));
        await page.waitForFunction(() =>
          Array.from(document.querySelectorAll(".md-mermaid.is-rendered")).every((el) => el.dataset.mermaidTheme === "light"),
          null,
          { timeout: 8000 }
        );
      }

      if (cfg.name === "mac") {
        await page.evaluate(() => window.scrollTo(0, 0));
        await page.waitForTimeout(100);
      }
      const shotPath = path.join(outDir, `rich-chat-${cfg.name}-${scheme}.png`);
      await page.screenshot({ path: shotPath });
      console.log("wrote", shotPath);
      await page.close();
    }
  }

  // Standalone Artifact Preview Host Mode (?mode=artifact): Markdown + HTML + Live Theme Sync
  for (const cfg of [
    { name: "mac", platform: "mac", width: 440, height: 820, scheme: "light" },
    { name: "mac", platform: "mac", width: 440, height: 820, scheme: "dark" },
    { name: "iphone", platform: "ios", width: 393, height: 852, scheme: "dark" },
  ]) {
    const page = await browser.newPage({
      viewport: { width: cfg.width, height: cfg.height },
      colorScheme: cfg.scheme,
      deviceScaleFactor: 2,
    });
    await page.route("**/*", (route) => {
      const u = route.request().url();
      if (u.startsWith("http://127.0.0.1") || u.startsWith("data:") || u.startsWith("about:") || u.startsWith("blob:")) {
        route.continue();
      } else {
        route.abort();
      }
    });
    page.on("pageerror", (e) => errors.push(`artifact-${cfg.name}-${cfg.scheme}: pageerror ${e.message}`));
    page.on("console", (m) => {
      if (m.type() === "error" && !/ERR_FAILED|net::ERR_FAILED/.test(m.text())) {
        errors.push(`artifact-${cfg.name}-${cfg.scheme}: console.error ${m.text()}`);
      }
    });

    await page.goto(`${baseUrl}/index.html?mode=artifact&platform=${cfg.platform}&theme=${cfg.scheme}`, { waitUntil: "networkidle" });
    await page.evaluate(({ md, scheme }) => {
      window.SwarmChat.receive({ type: "inset", top: 52, bottom: 72 });
      window.SwarmChat.receive({
        type: "setArtifact",
        sessionId: "conv-rich",
        relPath: "implementation_plan.md",
        name: "implementation_plan.md",
        kind: "markdown",
        content: md,
        theme: scheme,
      });
    }, { md: ARTIFACT_MD, scheme: cfg.scheme });

    await page.waitForFunction(() => document.querySelectorAll(".md-mermaid.is-rendered svg").length === 1, null, { timeout: 8000 });
    await page.waitForTimeout(150);

    const mdAudit = await page.evaluate(() => ({
      mode: document.documentElement.dataset.mode,
      dockHidden: document.getElementById("composer-dock").hidden,
      overflow: document.documentElement.scrollWidth > window.innerWidth + 1,
      hasAlert: Boolean(document.querySelector(".md-alert-important")),
      hasTable: Boolean(document.querySelector(".md-table-wrap table")),
    }));
    assert(mdAudit.mode === "artifact" && mdAudit.dockHidden, "artifact mode must hide composer dock");
    assert(!mdAudit.overflow, `artifact-md-${cfg.name}-${cfg.scheme}: horizontal overflow`);
    assert(mdAudit.hasAlert && mdAudit.hasTable, "artifact markdown missing alert or table");

    const mdShot = path.join(outDir, `artifact-md-${cfg.name}-${cfg.scheme}.png`);
    await page.screenshot({ path: mdShot });
    console.log("wrote", mdShot);

    // Switch to standalone HTML Generative UI artifact & verify live theme sync
    await page.evaluate(({ html, scheme }) => {
      window.SwarmChat.receive({
        type: "setArtifact",
        sessionId: "conv-rich",
        relPath: "widget.html",
        name: "widget.html",
        kind: "html",
        content: html,
        theme: scheme,
      });
    }, { html: WIDGET_HTML, scheme: cfg.scheme });
    await page.waitForTimeout(250);

    const htmlAudit = await page.evaluate(() => {
      const f = document.querySelector("iframe.artifact-html-frame");
      const r = f ? f.getBoundingClientRect() : null;
      return {
        exists: Boolean(f),
        sandbox: f?.getAttribute("sandbox") || "",
        top: r ? Math.round(r.top) : -1,
        bottom: r ? Math.round(r.bottom) : -1,
        height: r ? Math.round(r.height) : 0,
        overflow: document.documentElement.scrollWidth > window.innerWidth + 1,
      };
    });
    assert(
      htmlAudit.exists &&
      htmlAudit.sandbox === "allow-scripts" &&
      htmlAudit.top >= 52 &&
      htmlAudit.bottom <= cfg.height - 72 + 1 &&
      htmlAudit.height >= cfg.height - 52 - 72 - 2,
      `artifact HTML iframe must clear top/bottom insets: ${JSON.stringify(htmlAudit)}`
    );
    assert(!htmlAudit.overflow, `artifact-html-${cfg.name}-${cfg.scheme}: horizontal overflow`);

    if (cfg.name === "iphone" && cfg.scheme === "dark") {
      const htmlShot = path.join(outDir, `artifact-html-${cfg.name}-${cfg.scheme}.png`);
      await page.screenshot({ path: htmlShot });
      console.log("wrote", htmlShot);
    }

    await page.close();
  }

  assert(errors.length === 0, `Rich artifacts test errors:\n${errors.join("\n")}`);
  console.log("rich markdown, embeds & artifact host: ALL PASSED");
}

// The / and @ menus: agy's commands and skills after a leading /, every board agent after @ (ranked
// by the app, `Mentions.swift`; here a stand-in answers). No files.
async function runCompleteTest(browser, baseUrl, outDir) {
  const errors = [];
  const page = await browser.newPage({ viewport: { width: 1024, height: 760 }, colorScheme: "light", deviceScaleFactor: 2 });
  page.on("pageerror", (e) => errors.push(`complete: pageerror ${e.message}`));
  await page.addInitScript(() => {
    window.SwarmDemoComplete = (path) => {
      if (path.startsWith("/v1/complete/commands")) {
        return { commands: [
          { name: "goal", description: "Run until the specified goal is completely finished." },
          { name: "grill-me", description: "Interview me to align on a plan." },
          { name: "plan", description: "Plan carefully before executing a task." },
          { name: "agy-customizations", description: "Guide to rules, skills, plugins." },
        ] };
      }
      window.__agentQueries = (window.__agentQueries || []).concat([path]);
      if (!path.startsWith("/v1/complete/agents")) return null;
      const q = decodeURIComponent((/[?&]q=([^&]*)/.exec(path) || [])[1] || "").toLowerCase();
      // What the app answers: name, id and pinyin initials match (the ranking is unit-tested in Swift).
      const all = [
        { name: "reviewer", label: "reviewer", detail: "审阅改动", keys: "reviewer", shape: "goutte", face: "neutre", color: "#FF9500" },
        { name: "swipe-quote", label: "滑动引用", detail: "左滑一行加引用", keys: "swipe-quote hdyy", session: "c-swipe", shape: "round", face: "neutre", color: "#34C759" },
        { name: "kenil", label: "Infra", detail: "管理和开发 infra", keys: "kenil infra", session: "c-kenil", shape: "round", face: "neutre", color: "#B8309A" },
      ];
      return { items: all.filter((it) => !q || it.keys.split(" ").some((k) => k.startsWith(q)) || it.label.toLowerCase().startsWith(q)) };
    };
  });
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=mac`, { waitUntil: "networkidle" });
  await page.waitForTimeout(150);
  await page.evaluate(() => { window.__swarmSent = []; });
  const input = page.locator(".composer-input");
  const menu = page.locator(".complete-menu");
  const text = () => page.evaluate(() => document.querySelector(".composer-input").innerText.replace(/ /g, " "));
  await input.click();
  await page.evaluate(() => { document.querySelector(".composer-input").textContent = ""; });

  await page.keyboard.type("/g");
  await page.waitForTimeout(60);
  assert(await menu.isVisible(), "slash menu opens after /g");
  let titles = await page.locator(".complete-title").allInnerTexts();
  assert(titles[0] === "/goal" && titles.includes("/grill-me") && !titles.includes("/plan"), `slash ranking: ${titles}`);
  assert(titles.includes("/agy-customizations") === false, `prefix filter: ${titles}`);
  await page.screenshot({ path: path.join(outDir, "complete-slash.png") });
  await page.keyboard.press("ArrowDown");
  await page.keyboard.press("Enter");
  await page.waitForTimeout(40);
  assert((await text()) === "/grill-me ", `slash pick inserts the command: ${JSON.stringify(await text())}`);
  assert(!(await menu.isVisible()), "menu closes after a pick");
  let sends = await page.evaluate(() => window.__swarmSent.filter((m) => m.action === "send").length);
  assert(sends === 0, "Enter on the menu picks instead of sending");

  // A cross-group agent by name, by pinyin, by id; ⌃N and ⌃P move through the menu.
  await page.keyboard.type("what about @hd");
  await page.waitForTimeout(150);
  assert(await menu.isVisible(), "mention menu opens after @hd");
  titles = await page.locator(".complete-title").allInnerTexts();
  assert(titles[0] === "滑动引用", `@ by pinyin: ${titles}`);
  const asked = await page.evaluate(() => window.__agentQueries.filter((p) => p.startsWith("/v1/complete/agents")).pop());
  assert(/[?&]q=hd(&|$)/.test(asked), `the page asks the app for agents: ${asked}`);
  await page.keyboard.press("Tab");
  await page.waitForTimeout(40);
  assert((await text()) === "/grill-me what about @滑动引用 ", `the draft shows the name: ${JSON.stringify(await text())}`);
  const used = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "mentioned").pop());
  assert(used && used.name === "swipe-quote" && used.session === "c-swipe", `a pick counts as use: ${JSON.stringify(used)}`);

  await page.keyboard.type("and @");
  await page.waitForTimeout(150);
  titles = await page.locator(".complete-title").allInnerTexts();
  assert(titles.join() === "reviewer,滑动引用,Infra", `empty @ lists agents only, no files: ${titles}`);
  const icons = await page.evaluate(() => [...document.querySelectorAll(".complete-icon")].every((e) => e.querySelector("svg")));
  assert(icons, "every row shows the agent's mark");
  await page.keyboard.press("Control+n");
  await page.keyboard.press("Control+n");
  await page.keyboard.press("Control+p");
  let active = await page.locator(".complete-item.active .complete-title").innerText();
  assert(active === "滑动引用", `⌃N ⌃N ⌃P lands on the second row: ${active}`);
  await page.keyboard.press("ArrowDown");
  active = await page.locator(".complete-item.active .complete-title").innerText();
  assert(active === "Infra", `↓ moves too: ${active}`);
  await page.screenshot({ path: path.join(outDir, "complete-mention.png") });
  await page.keyboard.press("Escape");
  await page.waitForTimeout(40);
  assert(!(await menu.isVisible()), "Escape closes the menu");
  await page.keyboard.type("x");
  await page.waitForTimeout(150);
  assert(await menu.isVisible() === false, "a dismissed menu stays closed while the token grows");
  await page.keyboard.press("Backspace");
  await page.keyboard.press("Backspace");
  await page.keyboard.press("Backspace");
  await page.keyboard.type(" also @kenil");
  await page.waitForTimeout(150);
  titles = await page.locator(".complete-title").allInnerTexts();
  assert(titles[0] === "Infra", `@ by id: ${titles}`);
  await page.keyboard.press("Escape");
  await page.keyboard.type(" ok");
  await page.keyboard.press("Enter");
  await page.waitForTimeout(80);
  const sent = await page.evaluate(() => window.__swarmSent.filter((m) => m.action === "send").pop());
  assert(sent && sent.text === "/grill-me what about @swipe-quote and also @kenil ok", `picked names go out as ids, a typed @id stays: ${JSON.stringify(sent && sent.text)}`);

  // The sent message reads as @name with a highlighted command; an old @[/path] stays plain text.
  await page.evaluate(() => {
    const st = window.SwarmChat.getState();
    window.SwarmChat.receive({ type: "patch", sessionId: st.sessionId, upsert: [
      { id: "u-complete", ord: 999999, kind: "user", text: "/goal fix @[/repo/src/app/main.py] now", ts: Date.now() / 1000 },
    ] });
  });
  await page.waitForTimeout(120);
  const bubble = await page.evaluate(() => {
    const el = [...document.querySelectorAll(".user-text")].pop();
    return el ? { text: el.innerText, chip: !!el.querySelector(".mention-chip"), slash: !!el.querySelector(".slash-chip") } : null;
  });
  assert(bubble && bubble.text === "/goal fix @[/repo/src/app/main.py] now" && !bubble.chip && bubble.slash, `bubble: ${JSON.stringify(bubble)}`);
  assert(errors.length === 0, errors.join("\n"));
  await page.close();
  console.log("complete test: PASSED");
}

async function runHardwareKeyboardTest(browser, baseUrl) {
  const errors = [];

  // 1. iPad (platform=ios) with hardware keyboard: Enter steer, Shift/Alt+Enter newline,
  //    Cmd+Enter queue, IME protection, Cocoa Ctrl bindings, Escape, Reply into the draft,
  //    disconnect -> soft keyboard fallback -> reconnect, and no composer black hole.
  const page = await browser.newPage({
    viewport: { width: 1024, height: 1366 },
    colorScheme: "dark",
    deviceScaleFactor: 2,
  });
  page.on("pageerror", (e) => errors.push(`hwkb: pageerror ${e.message}`));
  page.on("console", (m) => {
    if (m.type() === "error") errors.push(`hwkb: console.error ${m.text()}`);
  });

  await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(150);

  // Verify CSS uses any-hover: hover so iPad trackpad/mouse hover works without sticky touch hover
  const cssText = fs.readFileSync(path.join(webRoot, "app.css"), "utf8");
  assert(cssText.includes("@media (any-hover: hover)"), "app.css must use @media (any-hover: hover)");
  assert(!cssText.includes("@media (hover: hover)"), "app.css must not keep @media (hover: hover)");

  // Simulate Swift init with hardwareKeyboard: true and keyboardOpen: false
  await page.evaluate(() => {
    window.__swarmSent = [];
    window.SwarmChat.receive({
      type: "init",
      platform: "ios",
      hardwareKeyboard: true,
      keyboardOpen: false,
      keyboardOffset: 0,
    });
  });

  let st = await page.evaluate(() => window.SwarmChat.getState());
  assert(st.platform === "ios" && st.hardwareKeyboard === true && st.hasHardwareKeyboard === true,
    `Expected ios + hardwareKeyboard=true, got ${JSON.stringify(st)}`);
  assert((await page.evaluate(() => document.documentElement.dataset.hwKeyboard)) === "1", "data-hw-keyboard should be 1");

  // Focus composer with hardware keyboard: no keyboard-open class, zero --kb-offset, dock flush at bottom
  const input = page.locator(".composer-input");
  await input.click();
  await page.evaluate(() => {
    window.SwarmChat.receive({
      type: "viewport",
      busyMs: 0,
      keyboardOpen: false,
      keyboardOffset: 0,
      settled: true,
    });
  });
  await page.waitForTimeout(80);
  const dockGeom = await page.evaluate(() => {
    const dock = document.getElementById("composer-dock");
    const r = dock.getBoundingClientRect();
    return {
      kbOpenClass: document.documentElement.classList.contains("keyboard-open"),
      kbOffset: getComputedStyle(document.documentElement).getPropertyValue("--kb-offset").trim(),
      bottomGap: Math.round(window.innerHeight - r.bottom),
    };
  });
  assert(!dockGeom.kbOpenClass && dockGeom.kbOffset === "0px" && Math.abs(dockGeom.bottomGap) <= 1,
    `iPad hardware keyboard must not lift composer dock: ${JSON.stringify(dockGeom)}`);

  // Shift+Enter and Alt+Enter insert newline without submitting; plain Enter submits (steer)
  await page.keyboard.type("iPad line 1");
  await page.keyboard.press("Shift+Enter");
  await page.keyboard.type("iPad line 2");
  await page.keyboard.press("Alt+Enter");
  await page.keyboard.type("iPad line 3");
  let sends = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "send"));
  assert(sends.length === 0, `Shift/Alt+Enter must not submit (got ${sends.length})`);

  await page.keyboard.press("Enter");
  sends = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "send"));
  assert(sends.length === 1 && sends[0].mode === "steer", `iPad hwkb Enter must submit steer (got ${JSON.stringify(sends)})`);
  assert(sends[0].text.includes("iPad line 1") && sends[0].text.includes("iPad line 2") && sends[0].text.includes("iPad line 3"),
    `Multiline text lost on iPad hwkb Enter: ${JSON.stringify(sends[0].text)}`);

  // Cmd+Enter submits queue
  await page.keyboard.type("queued on iPad");
  await page.keyboard.press("Meta+Enter");
  sends = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "send"));
  assert(sends.length === 2 && sends[1].mode === "queue", `iPad Cmd+Enter must submit queue (got ${JSON.stringify(sends[1])})`);

  // IME protection: isComposing, keyCode 229, compositionstart..compositionend + <80ms post-end guard
  await page.keyboard.type("中文输入");
  await page.evaluate(() => {
    const el = document.querySelector(".composer-input");
    el.focus();
    el.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", isComposing: true, bubbles: true, cancelable: true }));
    const ev229 = new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true });
    Object.defineProperty(ev229, "keyCode", { get: () => 229 });
    el.dispatchEvent(ev229);
    el.dispatchEvent(new CompositionEvent("compositionstart", { bubbles: true }));
    el.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
    el.dispatchEvent(new CompositionEvent("compositionend", { bubbles: true }));
    // Immediate post-compositionend Enter (<80ms) must also be blocked
    el.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  sends = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "send"));
  assert(sends.length === 2, `IME Enter events must never submit (got ${sends.length})`);

  // After 80ms cooldown, real Enter submits the composed text
  await page.waitForTimeout(100);
  await page.keyboard.press("Enter");
  sends = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "send"));
  assert(sends.length === 3 && sends[2].text === "中文输入", `Post-IME Enter must submit normally (got ${JSON.stringify(sends[2])})`);

  // Cocoa/Emacs Ctrl bindings work on iPad hardware keyboard
  await page.keyboard.type("hello ipad");
  await page.keyboard.press("Control+a");
  await page.keyboard.type("A");
  await page.keyboard.press("Control+e");
  await page.keyboard.type("Z");
  const emacsVal = await page.evaluate(() => document.querySelector(".composer-input").innerText);
  assert(emacsVal === "Ahello ipadZ", `Ctrl-A/Ctrl-E must work on iPad hwkb (got ${JSON.stringify(emacsVal)})`);
  await page.evaluate(() => { document.querySelector(".composer-input").textContent = ""; });

  // Reply on the iPad's hardware keyboard: the quote goes into the draft and the caret under it
  await page.evaluate(() => {
    window.SwarmChat.receive({ type: "command", name: "replySelection", payload: "quoted for iPad" });
  });
  await page.keyboard.type("ok");
  const ipadQuote = await page.evaluate(() => document.querySelector(".composer-input").innerText.replace(/\u200b/g, ""));
  assert(ipadQuote === "> quoted for iPad\nok", `Reply puts the quote in the draft with the caret below (got ${JSON.stringify(ipadQuote)})`);
  await page.evaluate(() => { document.querySelector(".composer-input").textContent = ""; });


  // Disconnect hardware keyboard dynamically -> plain Enter falls back to newline (touch soft keyboard)
  await page.evaluate(() => {
    window.SwarmChat.receive({ type: "hardwareKeyboard", connected: false });
  });
  st = await page.evaluate(() => window.SwarmChat.getState());
  assert(st.hardwareKeyboard === false && st.hasHardwareKeyboard === false,
    `Expected hardwareKeyboard=false after disconnect, got ${JSON.stringify(st)}`);
  assert((await page.evaluate(() => document.documentElement.dataset.hwKeyboard)) === "0", "data-hw-keyboard should be 0");

  await input.click();
  await page.keyboard.type("soft line 1");
  await page.keyboard.press("Enter");
  await page.keyboard.type("soft line 2");
  sends = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "send"));
  assert(sends.length === 3, `Plain Enter must NOT submit after hwkb disconnect (got ${sends.length})`);
  const softVal = await page.evaluate(() => document.querySelector(".composer-input").innerText);
  assert(softVal.includes("soft line 1") && softVal.includes("soft line 2"), `Soft Enter must insert newline (got ${JSON.stringify(softVal)})`);

  // Send button still submits in soft-keyboard mode
  await page.click(".send-btn");
  sends = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "send"));
  assert(sends.length === 4 && sends[3].text.includes("soft line 1"), "Send button submits in soft-keyboard mode");

  // Soft keyboard open/close viewport transition still toggles keyboard-open cleanly
  await page.evaluate(() => {
    window.SwarmChat.receive({ type: "viewport", busyMs: 0, keyboardOpen: true, keyboardOffset: 0, settled: true });
  });
  assert(await page.evaluate(() => document.documentElement.classList.contains("keyboard-open")),
    "Touch soft keyboard open must toggle html.keyboard-open");
  await page.evaluate(() => {
    window.SwarmChat.receive({ type: "viewport", busyMs: 0, keyboardOpen: false, keyboardOffset: 0, settled: true });
  });
  assert(!(await page.evaluate(() => document.documentElement.classList.contains("keyboard-open"))),
    "Touch soft keyboard close must remove html.keyboard-open");

  // Reconnect hardware keyboard dynamically -> plain Enter submits again
  await page.evaluate(() => {
    window.SwarmChat.receive({ type: "hardwareKeyboard", connected: true });
  });
  await input.click();
  await page.keyboard.type("reconnected submit");
  await page.keyboard.press("Enter");
  sends = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "send"));
  assert(sends.length === 5 && sends[4].text === "reconnected submit",
    `Reconnected hwkb Enter must submit (got ${JSON.stringify(sends[4])})`);

  await page.close();

  // 2. Native iPad WKWebView selection-reply pill: hidden for touch, shown above selection for mouse/trackpad
  const nativePage = await browser.newPage({
    viewport: { width: 1024, height: 900 },
    colorScheme: "dark",
    deviceScaleFactor: 2,
  });
  nativePage.on("pageerror", (e) => errors.push(`hwkb-native: pageerror ${e.message}`));
  nativePage.on("console", (m) => {
    if (m.type() === "error") errors.push(`hwkb-native: console.error ${m.text()}`);
  });
  await nativePage.addInitScript(() => {
    window.__nativePosts = [];
    window.webkit = {
      messageHandlers: {
        swarm: {
          postMessage(msg) { window.__nativePosts.push(msg); },
        },
      },
    };
  });
  await nativePage.goto(`${baseUrl}/index.html`, { waitUntil: "networkidle" });
  await nativePage.evaluate(() => {
    window.SwarmChat.receive({ type: "init", platform: "ios", hardwareKeyboard: true, keyboardOpen: false, keyboardOffset: 0 });
    window.SwarmChat.receive({
      type: "setSession",
      sessionId: "ipad-sel-test",
      state: "idle",
      items: [
        { id: "u1", ord: 1, kind: "user", text: "Check iPad selection" },
        { id: "a1", ord: 2, kind: "agent", text: "Trackpad drag selection should reveal the floating Reply pill on iPadOS." },
      ],
    });
  });
  await nativePage.waitForTimeout(100);

  // Touch selection -> pill must stay hidden (system touch callout handles Reply)
  await nativePage.evaluate(() => {
    const p = document.querySelector(".agent-body p");
    p.dispatchEvent(new PointerEvent("pointerdown", { pointerType: "touch", bubbles: true }));
    const range = document.createRange();
    range.selectNodeContents(p);
    const sel = window.getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
    document.dispatchEvent(new Event("selectionchange"));
  });
  await nativePage.waitForTimeout(80);
  const touchPillHidden = await nativePage.evaluate(() => document.getElementById("selection-reply").hidden);
  assert(touchPillHidden, "Native iPad touch selection must keep #selection-reply hidden");

  // Mouse/trackpad selection -> pill must appear above selection
  await nativePage.evaluate(() => {
    const p = document.querySelector(".agent-body p");
    p.dispatchEvent(new PointerEvent("pointerdown", { pointerType: "mouse", bubbles: true }));
    const range = document.createRange();
    range.selectNodeContents(p);
    const sel = window.getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
    document.dispatchEvent(new Event("selectionchange"));
  });
  await nativePage.waitForSelector("#selection-reply.visible", { timeout: 3000 });
  const mousePillPos = await nativePage.evaluate(() => {
    const pill = document.getElementById("selection-reply").getBoundingClientRect();
    const p = document.querySelector(".agent-body p").getBoundingClientRect();
    return { pillBottom: Math.round(pill.bottom), textTop: Math.round(p.top), hidden: document.getElementById("selection-reply").hidden };
  });
  assert(!mousePillPos.hidden && mousePillPos.pillBottom <= mousePillPos.textTop + 2,
    `Native iPad mouse/trackpad selection pill must show above selection: ${JSON.stringify(mousePillPos)}`);

  await nativePage.close();

  assert(errors.length === 0, `Hardware keyboard test errors:\n${errors.join("\n")}`);
  console.log("hardware keyboard & iPad pointer tests: ALL PASSED");
}

async function runVoiceInputTest(browser, baseUrl, outDir) {
  fs.mkdirSync(outDir, { recursive: true });
  const errors = [];
  const devices = [
    { name: "iphone", platform: "ios", width: 393, height: 852 },
    { name: "ipad", platform: "ios", width: 1180, height: 820 },
    { name: "mac", platform: "mac", width: 980, height: 760 },
  ];
  const waveLevels = [0.24, 0.42, 0.68, 0.94, 0.72, 0.52, 0.86, 0.98, 0.66, 0.48, 0.79, 0.88];
  const utterances = [
    { text: "Summarize the streaming ASR benchmark results across all three recordings, ", definite: true },
    { text: "and check whether the hotword list covers Swarm and Board.", definite: false },
  ];
  const partialText = utterances.map((u) => u.text).join("");
  const sent = (p, action) => p.evaluate((a) => (window.__swarmSent || []).filter((m) => m.action === a), action);
  const voiceState = (p) => p.evaluate(() => window.SwarmChat.getState().voice);
  const setDraft = (p, text) => p.evaluate((t) => {
    document.querySelector(".composer-input").textContent = t;
    window.__swarmSent = [];
  }, text);

  for (const d of devices) {
    for (const scheme of ["light", "dark"]) {
      const tag = `voice-${d.name}-${scheme}`;
      const p = await browser.newPage({ viewport: { width: d.width, height: d.height }, colorScheme: scheme, deviceScaleFactor: 2 });
      p.on("pageerror", (e) => errors.push(`${tag}: pageerror ${e.message}`));
      p.on("console", (m) => { if (m.type() === "error") errors.push(`${tag}: console.error ${m.text()}`); });
      await p.goto(`${baseUrl}/index.html?demo=chat&platform=${d.platform}`, { waitUntil: "networkidle" });
      await p.waitForTimeout(200);

      // Mic sits right before the send button, same size, SF Symbol.
      const idle = await p.evaluate(() => {
        const mic = document.querySelector(".voice-btn");
        const send = document.querySelector(".send-btn");
        const mr = mic.getBoundingClientRect();
        const sr = send.getBoundingClientRect();
        return {
          visible: getComputedStyle(mic).display !== "none" && mr.width > 20,
          leftOfSend: mr.right <= sr.left + 0.5 && sr.left - mr.right < 12,
          sameSize: Math.abs(mr.height - sr.height) < 0.5 && mr.width >= sr.width - 0.5,
          // The composer box is .glass: anything painting past it grows the glass (build 99).
          noOverhang: getComputedStyle(mic, "::after").content === "none" || getComputedStyle(mic, "::after").content === "normal",
          sf: Boolean(mic.querySelector('.sf-icon[data-sf="mic"]')),
        };
      });
      assert(idle.visible && idle.leftOfSend && idle.sameSize && idle.sf && idle.noOverhang, `${tag}: mic button layout ${JSON.stringify(idle)}`);
      if (scheme === "light") {
        const f = path.join(outDir, `voice-idle-${d.name}.png`);
        await p.screenshot({ path: f });
        console.log("wrote", f);
      }

      // Holding on the input no longer starts voice input.
      await setDraft(p, "Existing draft");
      const inRect = await p.locator(".composer-input").boundingBox();
      await p.mouse.move(inRect.x + inRect.width * 0.5, inRect.y + inRect.height * 0.5);
      await p.mouse.down();
      await p.waitForTimeout(500);
      await p.mouse.up();
      let v = await voiceState(p);
      assert(v.phase === "idle", `${tag}: holding the input must not start voice (got ${JSON.stringify(v)})`);

      // Tap mic: recording, draft kept aside, voiceStart posted, no horizontal jump.
      await setDraft(p, "Existing draft");
      const boxBefore = await p.locator(".composer-box").boundingBox();
      await p.locator(".voice-btn").click();
      v = await voiceState(p);
      assert(v.phase === "recording" && v.preDraft === "Existing draft", `${tag}: tap mic must record (got ${JSON.stringify(v)})`);
      assert((await sent(p, "voiceStart")).length === 1, `${tag}: voiceStart not posted`);
      const boxDuring = await p.locator(".composer-box").boundingBox();
      assert(Math.abs(boxDuring.x - boxBefore.x) <= 0.5 && Math.abs(boxDuring.width - boxBefore.width) <= 0.5, `${tag}: composer moved sideways`);
      // Recording keeps the panel's size: same height, the voice bar in the toolbar's row.
      const rowsBefore = boxBefore.height;
      assert(Math.abs(boxDuring.height - rowsBefore) <= 0.5 && Math.abs(boxDuring.y - boxBefore.y) <= 0.5,
        `${tag}: recording changed the composer's size: ${JSON.stringify({ before: boxBefore, during: boxDuring })}`);
      const rowFit = await p.evaluate(() => {
        const vb = document.querySelector(".composer-voice-bar").getBoundingClientRect();
        const send = document.querySelector(".send-btn").getBoundingClientRect();
        return Math.abs((vb.top + vb.bottom) / 2 - (send.top + send.bottom) / 2);
      });
      assert(rowFit <= 1, `${tag}: the voice bar is not on the toolbar's row (off by ${rowFit})`);
      const bar = await p.evaluate(() => {
        const b = document.querySelector(".composer-voice-bar");
        const buttons = [...b.querySelectorAll("button")].map((x) => x.dataset.voiceAction);
        return { shown: !b.hidden, buttons };
      });
      assert(bar.shown && JSON.stringify(bar.buttons) === JSON.stringify(["cancel", "stop", "send"]), `${tag}: recording bar ${JSON.stringify(bar)}`);

      await p.evaluate(({ levels, text, utterances }) => {
        for (const l of levels) window.SwarmChat.receive({ type: "voice", kind: "level", level: l });
        window.SwarmChat.receive({ type: "voice", kind: "partial", text, utterances });
      }, { levels: waveLevels, text: partialText, utterances });
      await p.waitForTimeout(200);
      const preview = await p.evaluate(() => ({
        confirmed: document.querySelector(".composer-voice-preview .voice-confirmed")?.textContent || "",
        pending: document.querySelector(".composer-voice-preview .voice-pending")?.textContent || "",
        bars: [...document.querySelectorAll(".voice-wave-bar")].map((b) => b.style.transform),
        overflow: document.documentElement.scrollWidth > window.innerWidth + 1,
        dockBottom: Math.round(document.getElementById("composer-dock").getBoundingClientRect().bottom),
      }));
      assert(preview.confirmed.includes("Existing draft") && preview.confirmed.includes("benchmark") && preview.pending.includes("hotword"),
        `${tag}: preview ${JSON.stringify(preview)}`);
      assert(preview.bars.some((t) => t && !t.includes("0.140")), `${tag}: wave must follow levels`);
      assert(!preview.overflow && preview.dockBottom <= d.height + 1, `${tag}: overflow or clipped dock`);
      const fRec = path.join(outDir, `voice-recording-${d.name}-${scheme}.png`);
      await p.screenshot({ path: fRec });
      console.log("wrote", fRec);

      // Cancel restores the draft.
      await p.locator('.composer-voice-bar [data-voice-action="cancel"]').click();
      const afterCancel = await p.evaluate(() => ({
        phase: window.SwarmChat.getState().voice.phase,
        text: document.querySelector(".composer-input").textContent,
        cancels: (window.__swarmSent || []).filter((m) => m.action === "voiceCancel").length,
        barHidden: document.querySelector(".composer-voice-bar").hidden,
      }));
      assert(afterCancel.phase === "idle" && afterCancel.text === "Existing draft" && afterCancel.cancels === 1 && afterCancel.barHidden,
        `${tag}: cancel ${JSON.stringify(afterCancel)}`);

      // Send: finalizing, then the final text (joined to the draft) is sent.
      await setDraft(p, "Existing draft");
      await p.locator(".voice-btn").click();
      await p.locator('.composer-voice-bar [data-voice-action="send"]').click();
      v = await voiceState(p);
      const ends = await sent(p, "voiceEnd");
      assert(v.phase === "finalizing" && ends.length === 1 && ends[0].mode === "send", `${tag}: send ${JSON.stringify({ v, ends })}`);
      if (scheme === "light") {
        const f = path.join(outDir, `voice-finalizing-${d.name}.png`);
        await p.screenshot({ path: f });
        console.log("wrote", f);
      }
      await p.evaluate(() => window.SwarmChat.receive({ type: "voice", kind: "final", mode: "send", text: "run the tests." }));
      await p.waitForTimeout(40);
      const sends = await sent(p, "send");
      assert(sends.length === 1 && sends[0].text === "Existing draft run the tests.", `${tag}: final send ${JSON.stringify(sends)}`);

      // Stop: the final text joins the draft in the editor, nothing is sent.
      await setDraft(p, "Existing draft");
      await p.locator(".voice-btn").click();
      await p.locator('.composer-voice-bar [data-voice-action="stop"]').click();
      v = await voiceState(p);
      const stopEnds = (await sent(p, "voiceEnd")).filter((m) => m.mode === "stop");
      const stopUi = await p.evaluate(() => ({
        stopSpin: !!document.querySelector(".voice-stop .spinner"),
        sendSpin: !!document.querySelector(".voice-send .spinner"),
      }));
      assert(v.phase === "finalizing" && v.finishMode === "stop" && stopEnds.length === 1 && stopUi.stopSpin && !stopUi.sendSpin,
        `${tag}: stop ${JSON.stringify({ v, stopEnds, stopUi })}`);
      await p.evaluate(() => window.SwarmChat.receive({ type: "voice", kind: "final", mode: "stop", text: "keep editing." }));
      await p.waitForTimeout(40);
      const stopped = await p.evaluate(() => ({
        phase: window.SwarmChat.getState().voice.phase,
        text: document.querySelector(".composer-input").textContent,
        sends: (window.__swarmSent || []).filter((m) => m.action === "send").length,
        barHidden: document.querySelector(".composer-voice-bar").hidden,
      }));
      assert(stopped.phase === "idle" && stopped.text === "Existing draft keep editing." && stopped.sends === 0 && stopped.barHidden,
        `${tag}: stop final ${JSON.stringify(stopped)}`);

      // A long transcript that keeps the recording's height: the panel stays on the window's foot
      // (ending voice input measured the shorter idle panel in between, and it hung below, build 314).
      await setDraft(p, "");
      await p.locator(".voice-btn").click();
      const longText = "Summarize the streaming ASR benchmark results across all three recordings and check the hotword list. ".repeat(3);
      await p.evaluate((t) => window.SwarmChat.receive({ type: "voice", kind: "partial", text: t, utterances: [{ text: t, definite: true }] }), longText);
      await p.waitForTimeout(60);
      await p.locator('.composer-voice-bar [data-voice-action="stop"]').click();
      // Measured in the same task as the transcript: --dock-height must already follow the text, not
      // wait for the next frame (a headless frame can come 60 ms late, so a timed wait was flaky).
      const foot = await p.evaluate((t) => {
        window.SwarmChat.receive({ type: "voice", kind: "final", mode: "stop", text: t });
        return Math.round(document.getElementById("composer-dock").getBoundingClientRect().bottom - window.innerHeight);
      }, longText);
      assert(Math.abs(foot) <= 1, `${tag}: after a long transcript the composer sits ${foot}px off the window's foot`);
      // On touch alone the stop button leaves the field unfocused (no keyboard); with a keyboard (the Mac)
      // it puts the cursor back. A tap on the field while recording stops it and goes on to edit. The
      // field keeps its background before the first word.
      const focusedInput = () => p.evaluate(() => document.activeElement === document.querySelector(".composer-input"));
      assert((await focusedInput()) === (d.platform === "mac"),
        `${tag}: the stop button focuses the field only with a keyboard`);
      await setDraft(p, "");
      await p.evaluate(() => document.activeElement && document.activeElement.blur());
      await p.locator(".voice-btn").click();
      const emptyField = await p.evaluate(() => {
        const el = document.querySelector(".composer-voice-preview");
        const cs = getComputedStyle(el);
        return { shown: cs.display !== "none" && el.getBoundingClientRect().height > 30, bg: cs.backgroundColor };
      });
      assert(emptyField.shown && !/rgba\(0, 0, 0, 0\)|transparent/.test(emptyField.bg), `${tag}: the field has its background before any text ${JSON.stringify(emptyField)}`);
      await p.locator(".composer-voice-preview").click();
      await p.evaluate(() => window.SwarmChat.receive({ type: "voice", kind: "final", mode: "stop", text: "edit me." }));
      await p.waitForTimeout(40);
      assert(await focusedInput(), `${tag}: a tap on the field ends recording into editing`);
      assert((await p.evaluate(() => document.querySelector(".composer-input").getAttribute("data-placeholder"))) === "Ask anything", `${tag}: the placeholder is Ask anything`);
      await p.evaluate(() => document.activeElement && document.activeElement.blur());

      // Send Audio as Attachment: the recording path rides at the end of the sent text.
      await setDraft(p, "");
      await p.locator(".voice-btn").click();
      await p.locator('.composer-voice-bar [data-voice-action="send"]').click();
      await p.evaluate(() => window.SwarmChat.receive({ type: "voice", kind: "final", mode: "send", text: "听一下录音。", audioPath: "/u/voice/a1.wav" }));
      await p.waitForTimeout(40);
      const audioSend = (await sent(p, "send")).pop();
      assert(audioSend && /^听一下录音。\n\n<voice-recording>\n[\s\S]*\/u\/voice\/a1\.wav\n[\s\S]*<\/voice-recording>$/.test(audioSend.text),
        `${tag}: audio attachment ${JSON.stringify(audioSend)}`);

      // Empty result sends nothing and puts the draft back.
      await setDraft(p, "Keep me");
      await p.locator(".voice-btn").click();
      await p.locator('.composer-voice-bar [data-voice-action="send"]').click();
      await p.evaluate(() => window.SwarmChat.receive({ type: "voice", kind: "final", mode: "send", text: "  " }));
      await p.waitForTimeout(40);
      const empty = await p.evaluate(() => ({
        text: document.querySelector(".composer-input").textContent,
        sends: (window.__swarmSent || []).filter((m) => m.action === "send").length,
      }));
      assert(empty.text === "Keep me" && empty.sends === 0, `${tag}: empty final ${JSON.stringify(empty)}`);

      // Errors restore the draft and show the message.
      await setDraft(p, "Keep me");
      await p.locator(".voice-btn").click();
      await p.evaluate(() => window.SwarmChat.receive({ type: "voice", kind: "error", message: "Microphone access denied" }));
      await p.waitForTimeout(40);
      const err = await p.evaluate(() => ({
        phase: window.SwarmChat.getState().voice.phase,
        text: document.querySelector(".composer-input").textContent,
        err: document.querySelector(".composer-error")?.textContent || "",
      }));
      assert(err.phase === "idle" && err.text === "Keep me" && err.err === "Microphone access denied", `${tag}: error ${JSON.stringify(err)}`);

      // Recordings kept on the device: a row each above the composer, retry and discard post back,
      // and their text arriving later (no recording in progress) joins the draft and is acknowledged.
      await setDraft(p, "Draft");
      await p.evaluate(() => window.SwarmChat.receive({ type: "voice", kind: "drafts", items: [
        { id: "d1", seconds: 83, state: "transcribing" },
        { id: "d2", seconds: 125, state: "failed" },
      ] }));
      await p.waitForTimeout(60);
      const rows = await p.evaluate(() => [...document.querySelectorAll(".voice-draft")].map((r) => ({
        id: r.dataset.id,
        text: r.textContent.replace(/\s+/g, " ").trim(),
        buttons: [...r.querySelectorAll("[data-voice-draft]")].map((b) => b.dataset.voiceDraft),
      })));
      assert(rows.length === 2 && rows[0].text.includes("Recording 1:23") && rows[0].text.includes("Transcribing")
        && rows[0].buttons.join() === "discard" && rows[1].text.includes("2:05") && rows[1].buttons.join() === "transcribe,discard",
        `${tag}: drafts ${JSON.stringify(rows)}`);
      {
        const f = path.join(outDir, `voice-drafts-${d.name}-${scheme}.png`);
        await p.screenshot({ path: f });
        console.log(`Saved ${f}`);
      }
      await p.locator('.voice-draft[data-id="d2"] [data-voice-draft="transcribe"]').click();
      await p.locator('.voice-draft[data-id="d1"] [data-voice-draft="discard"]').click();
      const ops = (await sent(p, "voiceDraft")).map((m) => `${m.id}:${m.op}`);
      assert(ops.join() === "d2:transcribe,d1:discard", `${tag}: draft ops ${JSON.stringify(ops)}`);
      await p.evaluate(() => window.SwarmChat.receive({ type: "voice", kind: "final", mode: "stop", text: "找回来的话。", draftId: "d2" }));
      await p.evaluate(() => window.SwarmChat.receive({ type: "voice", kind: "drafts", items: [] }));
      await p.waitForTimeout(40);
      const recovered = await p.evaluate(() => ({
        text: document.querySelector(".composer-input").textContent,
        rows: document.querySelectorAll(".voice-draft").length,
        acks: (window.__swarmSent || []).filter((m) => m.action === "voiceDelivered").map((m) => m.draftId),
        sends: (window.__swarmSent || []).filter((m) => m.action === "send").length,
      }));
      assert(recovered.text === "Draft找回来的话。" && recovered.rows === 0 && recovered.acks.join() === "d2" && recovered.sends === 0,
        `${tag}: recovered final ${JSON.stringify(recovered)}`);

      if (d.platform === "mac") {
        // Enter stops and keeps the text with the cursor at its end; a second Enter sends. Escape
        // cancels, right-click opens the microphone menu.
        await setDraft(p, "");
        await p.locator(".voice-btn").click();
        await p.keyboard.press("Enter");
        v = await voiceState(p);
        assert(v.phase === "finalizing" && v.finishMode === "stop", `${tag}: Enter ${JSON.stringify(v)}`);
        await p.evaluate(() => window.SwarmChat.receive({ type: "voice", kind: "final", mode: "stop", text: "dictated" }));
        await p.waitForTimeout(40);
        const afterEnter = await p.evaluate(() => ({
          text: document.querySelector(".composer-input").textContent,
          focused: document.activeElement === document.querySelector(".composer-input"),
          sends: (window.__swarmSent || []).filter((m) => m.action === "send").length,
        }));
        assert(afterEnter.text === "dictated" && afterEnter.focused && afterEnter.sends === 0,
          `${tag}: Enter keeps the text in a focused field ${JSON.stringify(afterEnter)}`);
        // With the cursor elsewhere, Enter sends the waiting draft.
        await p.evaluate(() => document.activeElement && document.activeElement.blur());
        await p.keyboard.press("Enter");
        await p.waitForTimeout(40);
        const unfocusedSends = await sent(p, "send");
        assert(unfocusedSends.length === 1, `${tag}: Enter with no field focused sends ${JSON.stringify(unfocusedSends)}`);
        await setDraft(p, "Keep on Esc");
        await p.locator(".voice-btn").click();
        await p.keyboard.press("Escape");
        await p.waitForTimeout(40);
        const esc = await p.evaluate(() => ({
          phase: window.SwarmChat.getState().voice.phase,
          text: document.querySelector(".composer-input").textContent,
        }));
        assert(esc.phase === "idle" && esc.text === "Keep on Esc", `${tag}: Escape ${JSON.stringify(esc)}`);
        await setDraft(p, "");
        await p.locator(".voice-btn").click({ button: "right" });
        const menus = await sent(p, "voiceInputMenu");
        v = await voiceState(p);
        assert(menus.length === 1 && v.phase === "idle", `${tag}: right-click ${JSON.stringify({ menus, v })}`);
      }

      await p.close();
    }
  }

  assert(errors.length === 0, `Voice input test errors:\n${errors.join("\n")}`);
  console.log("voice input tests: ALL PASSED");
}

async function launchBrowser() {
  try {
    return await chromium.launch();
  } catch (_) {}
  const cacheDir = path.join(os.homedir(), "Library", "Caches", "ms-playwright");
  if (fs.existsSync(cacheDir)) {
    const entries = fs.readdirSync(cacheDir).sort().reverse();
    for (const dir of entries) {
      const candidates = [
        path.join(cacheDir, dir, "chrome-headless-shell-mac-arm64", "chrome-headless-shell"),
        path.join(cacheDir, dir, "chrome-mac-arm64", "Google Chrome for Testing.app", "Contents", "MacOS", "Google Chrome for Testing"),
      ];
      for (const exe of candidates) {
        if (fs.existsSync(exe)) return chromium.launch({ executablePath: exe });
      }
    }
  }
  return chromium.launch({ channel: "chrome" });
}

// update_steps: one checklist per turn, updated in place, with the live area kept below it.
// Turns that follow each other with no message of the user's between them (another agent's hidden
// message or a timer opened the next one) read like one reply: the gap between them is the gap
// between paragraphs, plus the next turn's source line (build 355). Until build 278 an empty 22 px line, left over from the time/steps/Copy row,
// made a hole between them that looked like something failed to render.
async function runTurnGapTest(browser, baseUrl) {
  const page = await webkitPage(browser, { viewport: { width: 393, height: 852 } });
  await page.goto(`${baseUrl}/index.html?demo=none&platform=ios`);
  await page.waitForFunction(() => window.SwarmChat);
  const T = 1795660000;
  const agent = (id, ord, text) => ({ id, ord, kind: "agent", ts: T + ord, text });
  const items = [{ id: "u1", ord: 1, kind: "user", ts: T, text: "go" },
    agent("a2", 2, "First turn, first paragraph."), agent("a3", 3, "First turn, second paragraph."),
    { id: "i4", ord: 4, kind: "inbox", sender: "@watcher", fromCoordinator: false, ts: T + 4, text: "progress" },
    { id: "t5", ord: 5, kind: "tool", ts: T + 5, tool: { name: "run_command", icon: "terminal", act: ["Run", "Run"], detail: "x", status: "done" } },
    agent("a6", 6, "Second turn, first paragraph."), agent("a7", 7, "Second turn, second paragraph.")];
  await page.evaluate((m) => window.SwarmChat.receive(m), { type: "setSession", sessionId: "gap", title: "T", state: "idle", items });
  await page.waitForTimeout(300);
  const gaps = await page.evaluate(() => {
    const r = [...document.querySelectorAll(".agent-body")].map((e) => e.getBoundingClientRect());
    const src = document.querySelector(".turn-source").getBoundingClientRect();
    return { within: [r[1].top - r[0].bottom, r[3].top - r[2].bottom].map(Math.round),
      around: [src.top - r[1].bottom, r[2].top - src.bottom].map(Math.round) };
  });
  // The hidden message's turn opens with its source line: 20 px above it (like the user's message to the
  // reply), the paragraph gap below it.
  assert(gaps.within.every((g) => g === gaps.within[0]) && gaps.around[0] === 20 && gaps.around[1] === gaps.within[0],
    `paragraph gaps within turns and around the source line: ${JSON.stringify(gaps)}`);
  // Two of the user's messages in a row sit 8 px apart, like Messages.
  items.push({ id: "u8", ord: 8, kind: "user", ts: T + 8, text: "one" }, { id: "u9", ord: 9, kind: "user", ts: T + 9, text: "two" });
  await page.evaluate((m) => window.SwarmChat.receive(m), { type: "setSession", sessionId: "gap", title: "T", state: "idle", items });
  await page.waitForTimeout(300);
  const pair = await page.evaluate(() => {
    const b = [...document.querySelectorAll(".block-user")].slice(-2).map((e) => e.getBoundingClientRect());
    return Math.round(b[1].top - b[0].bottom);
  });
  assert(pair <= 10, `two messages in a row are ${pair}px apart`);
  // An agent reply 5 minutes or more after the one before it gets a left-aligned bare time line;
  // closer ones get none, and centered headers stay strictly for day boundaries.
  assert(await page.locator(".turn-source.turn-time").count() === 0, "no bare time stamp between messages a second apart");
  items.push(agent("a10", 300 + 9, "Five minutes later."), agent("a11", 300 + 10, "Right after."));
  await page.evaluate((m) => window.SwarmChat.receive(m), { type: "setSession", sessionId: "gap", title: "T", state: "idle", items });
  await page.waitForTimeout(300);
  const leftTimes = await page.evaluate(() => [...document.querySelectorAll(".turn-source.turn-time")].map((e) => e.parentElement.textContent));
  assert(leftTimes.length === 1 && leftTimes[0].includes("Five minutes later."), `left time stamps: ${JSON.stringify(leftTimes)}`);
  const daySeps = await page.evaluate(() => [...document.querySelectorAll(".time-sep")].map((e) => e.textContent));
  assert(daySeps.length === 1 && !/\d\d:\d\d/.test(daySeps[0]), `only one day heading at the top of an older chat: ${JSON.stringify(daySeps)}`);
  await page.close();
  console.log("turn gap test: PASSED");
}

async function runChecklistTest(browser, baseUrl) {
  const page = await webkitPage(browser, { viewport: { width: 393, height: 852 } });
  await page.goto(`${baseUrl}/index.html?demo=none&platform=ios`);
  await page.waitForFunction(() => window.SwarmChat);
  const T = 1795660000;
  const upd = (id, ord, list) => ({ id, ord, kind: "tool", ts: T + ord, tool: { name: "update_steps", status: "done", act: ["Update steps", "Update steps"], detail: "", steps: list.map(([status, title]) => ({ status, title })) } });
  const tool = (id, ord, status) => ({ id, ord, kind: "tool", ts: T + ord, tool: { name: "run_command", icon: "terminal", act: ["Run", "Run"], detail: `step ${id}`, status } });
  const items = [{ id: "u1", ord: 1, kind: "user", ts: T, text: "go" },
    upd("c2", 2, [["in_progress", "A"], ["pending", "B"]]), tool("t3", 3, "done")];
  const send = (state, its) => page.evaluate((m) => window.SwarmChat.receive(m), { type: "setSession", sessionId: "cl", title: "T", state, items: its });
  const look = () => page.evaluate(() => ({
    lists: document.querySelectorAll(".checklist").length,
    rows: [...document.querySelectorAll(".check-row")].map((r) => `${r.className.split(" ")[1]}:${r.querySelector(".check-title").textContent}`),
    shimmer: document.querySelectorAll(".checklist .shimmer").length,
    live: Boolean(document.querySelector(".live-area")),
    liveText: (document.querySelector(".live-area") || {}).textContent || "",
  }));
  await send("working", items);
  await page.waitForTimeout(300);
  let r = await look();
  assert(r.lists === 1 && r.shimmer === 1 && r.live, `first list: ${JSON.stringify(r)}`);
  assert(!/steps/i.test(r.liveText), `update_steps showed as a live row: ${r.liveText}`);
  items.push(upd("c4", 4, [["done", "A"], ["in_progress", "B"], ["in_progress", "C"]]));
  await send("working", items);
  await page.waitForTimeout(300);
  r = await look();
  assert(r.lists === 1 && r.live && r.shimmer === 2, `second update stays one list with the live area: ${JSON.stringify(r)}`);
  assert(r.rows.join(",") === "done:A,in_progress:B,in_progress:C", `latest list shown: ${r.rows}`);
  items.push(upd("c5", 5, [["done", "A"], ["done", "B"], ["skipped", "C"]]), { id: "a6", ord: 6, kind: "agent", ts: T + 6, text: "Done." });
  await send("idle", items);
  await page.waitForTimeout(300);
  r = await look();
  assert(r.lists === 1 && !r.live && r.shimmer === 0 && r.rows.join(",") === "done:A,done:B,skipped:C", `finished turn: ${JSON.stringify(r)}`);
  await page.close();
  console.log("checklist test: PASSED");
}

// The Board pane and the Overview map (index.html?mode=board, Web/board.js): the map as the page with
// flows, hover cards, focus and positions that hold still; the Board as posts by day newest first,
// open in place, #seq jumps, and a new post arriving as an append.
async function runBoardPaneTest(browser, baseUrl) {
  const now = new Date();
  const at = (minAgo) => {
    const d = new Date(now.getTime() - minAgo * 60000);
    const p = (n) => String(n).padStart(2, "0");
    return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}:00`;
  };
  const board = [
    { seq: 1, agent: "coordinator", kind: "brief", text: "@alpha Build the parser.\n\nDetails follow.", time: at(3000) },
    { seq: 2, agent: "alpha", text: "@coordinator [done] Parser done.\n\nSecond paragraph with more.", time: at(2990) },
    { seq: 3, agent: "coordinator", text: "@beta Review #2 please.", time: at(30) },
    { seq: 4, agent: "beta", text: "@alpha One question about `#2` and #2.", time: at(20) },
  ];
  const ts = Math.floor(now.getTime() / 1000);
  const members = [
    { name: "alpha", state: "working", conversation: "c-alpha", recent: [
      { kind: "thought", text: "The tokenizer needs a lookahead.", ts: ts - 120 },
      { kind: "tool", text: "Running pytest -q", icon: "terminal", ts: ts - 30, running: true },
    ] },
    { name: "beta", state: "waiting", conversation: "c-beta", activity: "Waiting for alpha", recent: [] },
    { name: "gamma", state: "killed", conversation: "c-gamma" },
  ];
  const coordinator = { name: "coordinator", conversation: "sw", state: "waiting" };

  // ---- The map (Overview): the whole page, the live members in one row, lines on rails, flows, focus.
  {
    const page = await webkitPage(browser, { viewport: { width: 393, height: 112 } });
    const errors = [];
    page.on("pageerror", (e) => errors.push(e.message));
    await page.goto(`${baseUrl}/index.html?mode=board&demo=none&platform=ios`);
    await page.waitForFunction(() => window.SwarmChat && window.SwarmBoard);
    const send = (m) => page.evaluate((x) => window.SwarmChat.receive(x), Object.assign({ view: "map" }, m));
    await send({ type: "setBoard", swarm: { id: "sw", members, board, channels: [], frames: [] }, coordinator });
    await page.waitForTimeout(200);
    const look = () => page.evaluate(() => {
      const nodes = [...document.querySelectorAll(".bg-node")].map((e) => ({ name: e.dataset.boardMember, x: parseFloat(e.style.left), y: parseFloat(e.style.top) }));
      nodes.sort((p, q) => p.x - q.x);
      return {
        row: nodes.map((n) => n.name).join(","),
        ys: [...new Set(nodes.map((n) => n.y))],
        gaps: [...new Set(nodes.slice(1).map((n, i) => Math.round(n.x - nodes[i].x)))],
        mid: Math.round((nodes[0].x + nodes[nodes.length - 1].x) / 2),
        box: (() => { const b = document.querySelector(".bg").getBoundingClientRect(); return [Math.round(b.width), Math.round(b.height)]; })(),
        edges: [...document.querySelectorAll(".bg-edge")].map((e) => e.dataset.k).sort(),
        // Each line with the side of the row it runs on, and how close it comes to the row's middle.
        sides: [...document.querySelectorAll(".bg-edge")].map((e) => { const b = e.getBBox(); return `${e.dataset.k} ${b.y + b.height < nodes[0].y ? "up" : b.y > nodes[0].y ? "down" : "across"}`; }).sort().join(),
        near: Math.min(...[...document.querySelectorAll(".bg-edge")].map((e) => { const b = e.getBBox(); return Math.min(Math.abs(b.y - nodes[0].y), Math.abs(b.y + b.height - nodes[0].y)); })),
        widths: [...new Set([...document.querySelectorAll(".bg-edge")].map((e) => getComputedStyle(e).strokeWidth))],
        flows: [...document.querySelectorAll(".bg-flow")].map((e) => e.dataset.k),
        list: document.querySelectorAll("[data-board-seq]").length,
        scroll: [document.documentElement.scrollHeight > window.innerHeight + 1, document.documentElement.scrollWidth > window.innerWidth + 1],
      };
    });
    let r = await look();
    // gamma is stopped, so it is not in the row; alpha and beta both belong right of the coordinator.
    assert(r.row === "coordinator,alpha,beta" && r.ys.length === 1 && r.ys[0] === 56 && r.gaps.join() === "48", `the row: ${JSON.stringify(r)}`);
    assert(r.box[0] === 393 && r.box[1] === 112 && !r.scroll[0] && !r.scroll[1] && r.list === 0 && r.mid === 197, `the map is the page, the row centred: ${JSON.stringify(r)}`);
    assert(r.edges.join() === "alpha beta,alpha coordinator" && r.sides === "alpha beta down,alpha coordinator up" && r.widths.join() === "1.5px" && r.near >= 8 && r.near <= 20,
      `the lines form a tree, the coordinator's above the row and the workers' below, each stopping short of its marks: ${JSON.stringify(r)}`);
    // alpha works on beta's question (#4, after alpha's own last post #2).
    assert(r.flows.join(",") === "alpha beta", `flow to alpha: ${JSON.stringify(r)}`);
    // Tap a member: it and its lines stay lit; tap empty space: all lit again. Nothing moves.
    await page.click('.bg-node[data-board-member="beta"]');
    const focus = await page.evaluate(() => ({
      focus: document.querySelector(".bg").classList.contains("focus"),
      on: [...document.querySelectorAll(".bg-node.on")].map((e) => e.dataset.boardMember).sort().join(","),
      sent: (window.__swarmSent || []).filter((m) => m.action === "mapSelect").map((m) => m.name).join(","),
    }));
    assert(focus.focus && focus.on === "alpha,beta,coordinator" && focus.sent === "beta", `focus: ${JSON.stringify(focus)}`);
    await page.mouse.click(4, 4);
    assert(!(await page.$(".bg.focus")), "focus cleared");
    assert((await look()).row === r.row, "focus keeps the row");
    // Subagents are their parent's hollow clones on its corner: no place in the row, no lines.
    const subs = [
      { name: "Backend Perf Engineer", kind: "subagent", parent: "coordinator", state: "working", conversation: "c-s1" },
      { name: "Log Auditor", kind: "subagent", parent: "coordinator", state: "working" },
      { name: "Dataset Checker", kind: "subagent", parent: "alpha", state: "working", conversation: "c-s3" },
    ];
    await send({ type: "setBoard", swarm: { id: "sw", members: members.concat(subs), board, channels: [], frames: [] }, coordinator });
    await page.waitForTimeout(100);
    const withSubs = await look();
    const clones = await page.evaluate(() => [...document.querySelectorAll(".bg-node")].map((n) =>
      `${n.dataset.boardMember}:${n.querySelectorAll(".bg-clone svg.bloub[data-hollow]").length}`).sort().join());
    assert(withSubs.row === r.row && withSubs.edges.join() === r.edges.join() && clones === "alpha:1,beta:0,coordinator:2",
      `subagents ride on their parents: ${clones} ${JSON.stringify(withSubs)}`);
    await send({ type: "setBoard", swarm: { id: "sw", members, board, channels: [], frames: [] }, coordinator });
    await page.waitForTimeout(100);
    if (process.env.SHOTS) {
      await send({ type: "setBoard", swarm: { id: "sw", members: members.concat(subs), board, channels: [], frames: [] }, coordinator });
      await page.waitForTimeout(150);
      await page.screenshot({ path: path.join(process.argv[2] || ".", "map-subagents.png") });
      await send({ type: "setBoard", swarm: { id: "sw", members, board, channels: [], frames: [] }, coordinator });
      await page.waitForTimeout(100);
    }
    const idle = members.map((m) => (m.name === "alpha" ? Object.assign({}, m, { state: "waiting" }) : m));
    await send({ type: "setBoard", append: true, swarm: { id: "sw", members: idle, board: [{ seq: 5, agent: "alpha", text: "@coordinator hi", time: at(1) }], channels: [], frames: [] }, coordinator });
    r = await look();
    assert(r.flows.length === 0 && r.row === "coordinator,alpha,beta", `alpha answered and waits, nothing flows: ${JSON.stringify(r)}`);
    // A newcomer joins its side; nobody changes sides or order.
    await send({ type: "setBoard", append: true, swarm: { id: "sw", members: members.concat([{ name: "delta", state: "working", conversation: "c-delta" }]), board: [{ seq: 6, agent: "coordinator", text: "@delta hello", time: at(1) }], channels: [], frames: [] }, coordinator });
    r = await look();
    assert(r.row === "coordinator,alpha,beta,delta" && r.flows.includes("coordinator delta") && r.sides.includes("coordinator delta up"), `a new member joins at the end, its brief flows along the rail: ${JSON.stringify(r)}`);
    // A crowd: the row grows to both sides, wider than the page, which then scrolls sideways only.
    const crowd = ["e1", "e2", "e3", "e4", "e5", "e6", "e7"].map((name) => ({ name, state: "working", conversation: `c-${name}` }));
    await send({ type: "setBoard", append: true, swarm: { id: "sw", members: members.concat([{ name: "delta", state: "working", conversation: "c-delta" }], crowd), board: crowd.map((m, i) => ({ seq: 7 + i, agent: "coordinator", text: `@${m.name} go`, time: at(1) })), channels: [], frames: [] }, coordinator });
    r = await look();
    assert(r.row === "e6,e4,e2,coordinator,alpha,beta,delta,e1,e3,e5,e7" && r.box[0] > 393 && !r.scroll[0] && r.scroll[1], `a crowd: ${JSON.stringify(r)}`);
    const inBox = await page.evaluate(() => [...document.querySelectorAll(".bg-edge")].every((e) => { const b = e.getBBox(); return b.y >= 2 && b.y + b.height <= 110; }));
    assert(inBox, "every line stays inside the strip");
    assert(!errors.length, `page errors: ${errors}`);
    await page.close();
  }

  // ---- The Board: every message by day, newest first, opened in place.
  const page = await webkitPage(browser, { viewport: { width: 393, height: 852 } });
  const errors = [];
  page.on("pageerror", (e) => errors.push(e.message));
  await page.goto(`${baseUrl}/index.html?mode=board&demo=none&platform=ios`);
  await page.waitForFunction(() => window.SwarmChat && window.SwarmBoard);
  const send = (m) => page.evaluate((x) => window.SwarmChat.receive(x), m);
  await send({ type: "setBoard", swarm: { id: "sw", members, board, channels: [], frames: [] }, coordinator });
  await page.waitForTimeout(200);
  const look = () => page.evaluate(() => ({
    graph: document.querySelectorAll(".bg").length,
    seqs: [...document.querySelectorAll("[data-board-seq]")].map((e) => +e.dataset.boardSeq),
    days: [...document.querySelectorAll(".time-sep")].map((e) => e.textContent),
    open: [...document.querySelectorAll(".bm.open")].map((e) => +e.dataset.boardSeq),
    overflow: document.documentElement.scrollWidth > window.innerWidth + 1,
  }));
  let r = await look();
  assert(r.graph === 0, "the Board has no map");
  assert(r.seqs.join(",") === "4,3,2,1" && r.days[0] === "Today", `newest first by day: ${JSON.stringify(r)}`);
  assert(!r.overflow, "horizontal overflow");
  const head4 = await page.textContent('[data-board-seq="4"] .bm-head');
  assert(/beta/.test(head4) && /alpha/.test(head4), `who to whom: ${head4}`);
  // Open in place: full text, #seq links outside code only.
  await page.click('[data-board-seq="4"] .bm-body');
  r = await look();
  assert(r.open.join(",") === "4", `opened: ${r.open}`);
  const links = await page.$$eval('[data-board-seq="4"] a[href^="#seq-"]', (as) => as.map((a) => a.getAttribute("href")));
  assert(links.join(",") === "#seq-2", `seq links: ${links}`);
  assert(/`|\]\(/.test(await page.textContent('[data-board-seq="4"] code')) === false, "code untouched");
  await page.click('[data-board-seq="4"] a[href="#seq-2"]');
  await page.waitForTimeout(100);
  r = await look();
  assert(r.open.includes(2), `jump opens #2: ${r.open}`);
  // The open message closes from its header, not from its body.
  await page.click('[data-board-seq="4"] .bm-body');
  assert((await look()).open.includes(4), "body tap keeps it open");
  await page.click('[data-board-seq="4"] .bm-time');
  assert(!(await look()).open.includes(4), "header tap closes it");
  // A new post comes as an append.
  await send({ type: "setBoard", append: true, swarm: { id: "sw", members, board: [{ seq: 5, agent: "alpha", text: "@coordinator hi", time: at(1) }], channels: [], frames: [] }, coordinator });
  r = await look();
  assert(r.seqs.join(",") === "5,4,3,2,1", `append: ${r.seqs}`);
  // A member chip in a header opens that member.
  await page.evaluate(() => { window.__swarmSent = []; });
  await page.click('[data-board-seq="5"] [data-open-member="c-alpha"]');
  const sent = await page.evaluate(() => window.__swarmSent);
  assert(sent.some((m) => m.action === "openMember" && m.sessionId === "c-alpha"), `openMember: ${JSON.stringify(sent)}`);
  assert(!errors.length, `page errors: ${errors}`);
  await page.close();
  console.log("board pane test: PASSED");
}

// Answering ask_question: the live card turns into the answered card in place once swarmd has the
// answer, and the answered step grows from that card's height (no collapse, no fade), showing the pick.
async function runQuestionTest(browser, baseUrl) {
  const page = await webkitPage(browser, { viewport: { width: 900, height: 900 } });
  const errors = [];
  page.on("pageerror", (e) => errors.push(e.message));
  await page.goto(`${baseUrl}/index.html?demo=none&platform=mac`);
  await page.waitForFunction(() => window.SwarmChat);
  const T = 1795682000;
  const items = [];
  for (let i = 0; i < 6; i += 1) {
    items.push({ id: `u${i}`, ord: i * 10, kind: "user", ts: T + i * 10, text: `hello ${i}` });
    items.push({ id: `a${i}`, ord: i * 10 + 5, kind: "agent", ts: T + i * 10 + 5, text: `reply ${i}` });
  }
  const pick = "务实长程训练环境：守住不泄题、物理隔离等硬底线";
  const ask = { id: "s9", ord: 400, kind: "tool", ts: T + 400, tool: { name: "ask_question", status: "running", icon: "help", act: ["Ask", "Ask"], detail: "Q?" } };
  items.push(ask);
  const question = { id: "rid1", title: "Q?", options: [], questions: [{ key: "q1", title: "合格标准定在哪一档？", multi: false,
    options: [{ id: "1", name: pick, recommended: true }, { id: "2", name: "标杆级多阶段" }], other: "q1_other" }] };
  const send = (m) => page.evaluate((x) => window.SwarmChat.receive(x), m);
  await send({ type: "setSession", sessionId: "q", title: "T", state: { working: true, question }, working: true, items, question });
  await page.waitForTimeout(400);
  await page.click(".question-opt");
  await page.click("[data-q-submit]");
  await send({ type: "patch", sessionId: "q", question: null });
  await page.waitForTimeout(100);
  const mid = await page.evaluate(() => {
    const slot = document.querySelector("[data-slot='question']");
    return { hidden: slot.hidden, text: slot.textContent, h: slot.offsetHeight };
  });
  assert(!mid.hidden && mid.text.includes(pick) && !mid.text.includes("Recommended"), `answered card in place: ${JSON.stringify(mid)}`);
  const done = { ...ask, tool: { ...ask.tool, status: "done", output: `A1: (Recommended) ${pick}`,
    args: JSON.stringify({ questions: [{ question: "合格标准定在哪一档？", options: [`(Recommended) ${pick}`, "标杆级多阶段"] }] }) } };
  await send({ type: "patch", sessionId: "q", upsert: [done] });
  // A patch renders in the next animation frame (scheduleChatRender); a fixed 30 ms missed slow frames.
  await page.evaluate(() => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r))));
  const after = await page.evaluate(() => {
    const el = document.querySelector('[data-block-id="s9"]');
    const slot = document.querySelector("[data-slot='question']");
    return { fade: el.classList.contains("fade-in"), h: el.getBoundingClientRect().height, slot: slot.hidden, text: el.textContent };
  });
  assert(!after.fade && after.slot && after.h > mid.h * 0.6, `answered step takes the card's place: ${JSON.stringify(after)}`);
  assert(after.text.includes(pick) && !after.text.includes("No answer") && !after.text.includes("(Recommended)"), `answer shown: ${after.text}`);
  assert(!errors.length, `page errors: ${errors}`);
  await page.close();
  console.log("question test: PASSED");
}

// press.js: glass buttons grow while held and cancel when dragged away; rows light after the scroll
// delay (or flash on a quick tap); a press never blocks the click.
// Swipe to quote (app.js): a block dragged left past 60 pt goes into the composer as a "> " quote,
// once; below that nothing happens; the block springs back; a vertical drag still scrolls; a code
// block, a table row and a formula give their source; a trackpad's two-finger swipe does the same.
const SWIPE_TEXT = [
  "First paragraph to quote.",
  "",
  "- list item one",
  "- list item two",
  "",
  "| Name | Value |",
  "| --- | --- |",
  "| alpha | 1 |",
  "| beta | 2 |",
  "",
  "| Stage | Cold | Warm | Cache key | Notes | Owner | Status |",
  "| --- | --- | --- | --- | --- | --- | --- |",
  "| Local build both platforms | 180s | 18s | SourcePackages and DerivedData | Clean worktree every time | builder | done |",
  "",
  "```js",
  "const x = 1;",
  "```",
  "",
  "$$E = mc^2$$",
  "",
  "Last paragraph.",
].join("\n");

async function runSwipeQuoteTest(browser, baseUrl, outDir) {
  const context = await browser.newContext({ viewport: { width: 393, height: 852 }, hasTouch: true, isMobile: true, colorScheme: "light" });
  const page = await context.newPage();
  const errors = [];
  page.on("pageerror", (e) => errors.push(e.message));
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(300);
  await page.evaluate((text) => {
    window.SwarmChat.receive({ type: "patch", sessionId: "demo-chat-1", upsert: [{ id: "s-swipe", ord: 991, kind: "agent", text }] });
  }, SWIPE_TEXT);
  await page.waitForTimeout(400);
  const cdp = await context.newCDPSession(page);
  const touch = (type, x, y) => cdp.send("Input.dispatchTouchEvent", { type, touchPoints: type === "touchEnd" ? [] : [{ x, y }] });
  const body = '[data-block-id="s-swipe"] .agent-body';
  // The demo's composer may hold a target chip; only what follows it counts.
  const rawDraft = () => page.evaluate(() => document.querySelector(".composer-input").innerText.replace(/\u200b/g, ""));
  const start = await rawDraft();
  const draft = async () => (await rawDraft()).slice(start.length);
  // Brings the element into view above the composer and returns a point on it.
  // (The page's bottom follower may move it once more, so the point is read after it settles.)
  const pointOn = async (sel) => {
    await page.evaluate((sel) => document.querySelector(sel).scrollIntoView({ block: "center" }), sel);
    await page.waitForTimeout(250);
    return page.evaluate((sel) => {
      const el = document.querySelector(sel);
      const r = el.getBoundingClientRect();
      return { x: Math.min(r.left + r.width / 2, r.right - 40), y: r.top + Math.min(r.height / 2, 10) };
    }, sel);
  };
  const transformOf = (sel) => page.evaluate((sel) => document.querySelector(sel).style.transform, sel);
  const swipeLeft = async (sel, dist, midCheck, shot) => {
    const p = await pointOn(sel);
    await touch("touchStart", p.x, p.y);
    const steps = 8;
    for (let i = 1; i <= steps; i++) { await touch("touchMove", p.x - (dist * i) / steps, p.y + i * 0.4); await page.waitForTimeout(16); }
    const mid = midCheck ? await midCheck() : null;
    if (shot) await page.screenshot({ path: path.join(outDir, `${shot}.png`) });
    await touch("touchEnd");
    await page.waitForTimeout(500);
    return mid;
  };

  const para = `${body} > p:first-child`;
  // Below the threshold: follows the finger, then springs back, no quote.
  await page.evaluate(() => { window.__swarmSent = []; });
  const short = await swipeLeft(para, 40, () => transformOf(para));
  assert(/translateX\(-\d/.test(short || ""), `the block follows the finger (${short})`);
  assert((await draft()).trim() === "", `below 60 pt nothing is quoted (${JSON.stringify(await draft())})`);
  assert((await transformOf(para)) === "", "it springs back after a short swipe");
  assert(!(await page.evaluate(() => (window.__swarmSent || []).some((m) => m.action === "haptic"))), "no haptic below the threshold");

  // Past it: the reply mark shows, one haptic, the paragraph is quoted, the keyboard stays down.
  fs.mkdirSync(outDir, { recursive: true });
  const mid = await swipeLeft(para, 100, () => page.evaluate(() => {
    const m = document.querySelector(".swipe-mark");
    return { shown: !m.hidden && parseFloat(m.style.opacity) > 0.9, armed: m.classList.contains("armed") };
  }), "swipe-iphone-light");
  assert(mid.shown && mid.armed, `the reply mark shows past the threshold (${JSON.stringify(mid)})`);
  const haptics = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "haptic").length);
  assert(haptics === 1, `one light haptic when crossing (${haptics})`);
  assert((await draft()).trim() === "> First paragraph to quote.", `the paragraph is quoted (${JSON.stringify(await draft())})`);
  assert((await transformOf(para)) === "", "it springs back after quoting");
  assert(!(await page.evaluate(() => document.activeElement && document.activeElement.closest(".composer-input"))), "a touch swipe does not raise the keyboard");

  // Again: no duplicate. Then more blocks, in the order swiped.
  await swipeLeft(para, 100);
  await swipeLeft(`${body} li:nth-child(2)`, 100);
  await swipeLeft(`${body} tbody tr:first-child td:first-child`, 100);
  await swipeLeft(`${body} .md-code pre`, 100);
  await swipeLeft(`${body} .md-math`, 100);
  // A wide table that can still scroll left: the swipe scrolls it and quotes nothing; once at its
  // end, the row is quoted.
  await page.evaluate((sel) => document.querySelectorAll(`${sel} .md-table-wrap`)[1].setAttribute("data-wide", ""), body);
  const wide = `${body} .md-table-wrap[data-wide]`;
  const wideInfo = await page.evaluate((sel) => { const w = document.querySelector(sel); return { over: w.scrollWidth - w.clientWidth, left: w.scrollLeft }; }, wide);
  assert(wideInfo.over > 20, `the wide table scrolls sideways on the phone (${wideInfo.over}px)`);
  const midDraft = await draft();
  await swipeLeft(`${wide} tbody td:first-child`, 100);
  assert((await draft()) === midDraft, `a swipe on a table that can still scroll quotes nothing:\n${await draft()}`);
  await page.evaluate((sel) => { const w = document.querySelector(sel); w.scrollLeft = w.scrollWidth; }, wide);
  await page.waitForTimeout(100);
  await swipeLeft(`${wide} tbody td:last-child`, 100);
  const wideDraft = (await draft()).slice(midDraft.length);
  assert(/> Stage: Local build both platforms\n(> .*\n)*> Status: done/.test(wideDraft), `at its end the row is quoted:\n${wideDraft}`);
  const all = (await draft()).slice(0, midDraft.length);
  const want = [
    "> First paragraph to quote.",
    "> list item two",
    "> Name: alpha\n> Value: 1",
    "> ```js\n> const x = 1;\n> ```",
    "> $$E = mc^2$$",
  ].join("\n\n");
  assert(all.trim() === want, `quotes in the order swiped, none twice, sources kept:\n${all}\n---want---\n${want}`);

  // A vertical drag scrolls and quotes nothing.
  const before = await draft();
  const p = await pointOn(`${body} > p:last-child`);
  const y0 = await page.evaluate(() => window.scrollY);
  await touch("touchStart", p.x, p.y);
  for (let i = 1; i <= 10; i++) { await touch("touchMove", p.x - i * 2, p.y + i * 25); await page.waitForTimeout(16); }
  const vt = await transformOf(`${body} > p:last-child`);
  await touch("touchEnd");
  await page.waitForTimeout(400);
  const y1 = await page.evaluate(() => window.scrollY);
  assert(vt === "", `a vertical drag does not move the block (${vt})`);
  assert(Math.abs(y1 - y0) > 40, `a vertical drag still scrolls (${y0} -> ${y1})`);
  assert((await draft()) === before, "a vertical drag quotes nothing");

  // The 56 pt strips along both sides belong to the drawers (--edge-swipe, Space.edgeSwipe): a swipe
  // starting in them quotes nothing, right at the bezel or just inside the strip's inner edge; one
  // starting just past it quotes as anywhere else.
  const edge = await page.evaluate(() => parseFloat(getComputedStyle(document.documentElement).getPropertyValue("--edge-swipe")));
  assert(edge === 56, `the drawers' edge strip is 56 pt (${edge})`);
  const swipeFromX = async (x0) => {
    const e = await pointOn(`${body} > p:last-child`);
    await touch("touchStart", x0, e.y);
    for (let i = 1; i <= 8; i++) { await touch("touchMove", Math.max(1, x0 - i * 15), e.y); await page.waitForTimeout(16); }
    await touch("touchEnd");
    await page.waitForTimeout(400);
  };
  for (const x0 of [393 - 10, 393 - 50, 50, 10]) {
    await swipeFromX(x0);
    assert((await draft()) === before, `a swipe starting ${x0} pt from the left, inside an edge strip, quotes nothing`);
  }
  await swipeFromX(393 - 63);
  const pastEdge = (await draft()).slice(before.length);
  assert(pastEdge.trim() === "> Last paragraph.", `a swipe starting just past the strip quotes (${JSON.stringify(pastEdge)})`);
  assert(errors.length === 0, `no page errors: ${errors.join("; ")}`);
  await page.emulateMedia({ colorScheme: "dark" });
  await swipeLeft(`${body} li:first-child`, 100, null, "swipe-iphone-dark");
  await context.close();

  // Mac: a two-finger swipe on the trackpad.
  const mac = await browser.newPage({ viewport: { width: 980, height: 820 }, colorScheme: "light" });
  await mac.goto(`${baseUrl}/index.html?demo=chat&platform=mac`, { waitUntil: "networkidle" });
  await mac.waitForTimeout(300);
  await mac.evaluate((text) => {
    window.SwarmChat.receive({ type: "patch", sessionId: "demo-chat-1", upsert: [{ id: "s-swipe", ord: 991, kind: "agent", text }] });
  }, SWIPE_TEXT);
  await mac.waitForTimeout(400);
  await mac.evaluate((sel) => document.querySelector(sel).scrollIntoView({ block: "center" }), `${body} > p:last-child`);
  await mac.waitForTimeout(250);
  const mp = await mac.evaluate((sel) => {
    const el = document.querySelector(sel);
    const r = el.getBoundingClientRect();
    return { x: r.left + 40, y: r.top + r.height / 2 };
  }, `${body} > p:last-child`);
  const macStart = await mac.evaluate(() => document.querySelector(".composer-input").innerText.replace(/\u200b/g, ""));
  const macDraftNow = () => mac.evaluate(() => document.querySelector(".composer-input").innerText.replace(/\u200b/g, "")).then((t) => t.slice(macStart.length).trim());
  // A trackpad sends a wheel event every frame; Playwright's mouse.wheel takes ~180 ms a call here,
  // longer than the quiet spell that ends the gesture, so the frames are sent from the page.
  const wheel = (dx, n) => mac.evaluate(({ x, y, dx, n }) => new Promise((done) => {
    const target = document.elementFromPoint(x, y);
    let i = 0;
    const tick = () => {
      if (i++ >= n) { done(); return; }
      target.dispatchEvent(new WheelEvent("wheel", { deltaX: dx, deltaY: 0, clientX: x, clientY: y, bubbles: true, cancelable: true }));
      setTimeout(tick, 16);
    };
    tick();
  }), { x: mp.x, y: mp.y, dx, n });
  await wheel(4, 4);
  await mac.waitForTimeout(400);
  const macShort = await macDraftNow();
  await wheel(10, 12);
  await mac.waitForTimeout(400);
  const macDraft = await macDraftNow();
  assert(macShort === "", `a small trackpad swipe quotes nothing (${macShort})`);
  assert(macDraft === "> Last paragraph.", `a trackpad swipe quotes the block (${JSON.stringify(macDraft)})`);
  const macT = await mac.evaluate((sel) => document.querySelector(sel).style.transform, `${body} > p:last-child`);
  assert(macT === "", `the block springs back on the Mac (${macT})`);
  // The Mac app tells the page where the fingers are (`trackpad`), read from the real events'
  // phases. Fingers held still or slowing down keep the block where they put it; it springs back
  // only when they lift, and the momentum after that moves nothing and quotes nothing more.
  await mac.evaluate(() => { document.querySelector(".composer-input").innerText = ""; });
  await mac.evaluate((sel) => document.querySelector(sel).scrollIntoView({ block: "center" }), `${body} > p:first-child`);
  await mac.waitForTimeout(250);
  const fp = await mac.evaluate((sel) => {
    const r = document.querySelector(sel).getBoundingClientRect();
    return { x: r.left + 40, y: r.top + r.height / 2 };
  }, `${body} > p:first-child`);
  const pad = (state) => mac.evaluate((s) => window.SwarmChat.trackpad(s), state);
  const frames = (deltas) => mac.evaluate(({ x, y, deltas }) => new Promise((done) => {
    const target = document.elementFromPoint(x, y);
    let i = 0;
    const tick = () => {
      if (i >= deltas.length) { done(); return; }
      target.dispatchEvent(new WheelEvent("wheel", { deltaX: deltas[i++], deltaY: 0, clientX: x, clientY: y, bubbles: true, cancelable: true }));
      setTimeout(tick, 16);
    };
    tick();
  }), { x: fp.x, y: fp.y, deltas });
  const shiftOf = () => mac.evaluate((sel) => {
    const m = /translateX\((-?[\d.]+)px\)/.exec(document.querySelector(sel).style.transform);
    return m ? -parseFloat(m[1]) : 0;
  }, `${body} > p:first-child`);
  const draftNow = () => mac.evaluate(() => document.querySelector(".composer-input").innerText.replace(/\u200b/g, "").trim());
  const momentum = [];
  for (let d = 76; d >= 1; d *= 0.94) momentum.push(Math.round(d));
  await pad("down");
  await frames([10, 30, 60, 80, 80, 40, 20, 10, 5, 2, 1]); // a hard pull that slows to a stop
  await mac.waitForTimeout(500); // and held there
  const held = await shiftOf();
  await pad("lift");
  const lifted = await shiftOf();
  await frames(momentum);
  const after = await shiftOf();
  await mac.waitForTimeout(400);
  const flickDraft = await draftNow();
  console.log(`trackpad: held ${held.toFixed(1)}px, ${lifted}px on lift, ${after}px through ${momentum.length} momentum frames`);
  assert(held > 60 && held <= 60 + 24, `fingers held still keep the block past the threshold, at most 24px over (${held})`);
  assert(lifted === 0 && after === 0, `the block springs back on lift and momentum moves nothing (${lifted}, ${after})`);
  assert((flickDraft.match(/^> /gm) || []).length === 1, `quoted once (${JSON.stringify(flickDraft)})`);
  // Fingers that stop short of the threshold: lift, then momentum, quotes nothing.
  await mac.evaluate(() => { document.querySelector(".composer-input").innerText = ""; });
  await pad("rest");
  await pad("down");
  await frames([4, 10, 16, 18]);
  await pad("lift");
  await frames(momentum);
  await mac.waitForTimeout(400);
  const shortDraft = await draftNow();
  assert(shortDraft === "", `momentum after a short swipe quotes nothing (${JSON.stringify(shortDraft)})`);
  await pad("rest");
  await mac.close();
  console.log("swipe quote test: PASSED");
}

async function runPressTest(browser, baseUrl) {
  const context = await browser.newContext({ viewport: { width: 393, height: 852 }, hasTouch: true, isMobile: true, colorScheme: "light" });
  const page = await context.newPage();
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(400);
  const cdp = await context.newCDPSession(page);
  const touch = (type, x, y) => cdp.send("Input.dispatchTouchEvent", { type, touchPoints: type === "touchEnd" ? [] : [{ x, y }] });
  const center = async (sel) => page.evaluate((sel) => {
    const r = document.querySelector(sel).getBoundingClientRect();
    return { x: r.left + r.width / 2, y: r.top + r.height / 2 };
  }, sel);
  const scaleOf = (sel) => page.evaluate((sel) => parseFloat((document.querySelector(sel).style.scale || "1").split(" ")[0]), sel);
  const menuOpen = () => page.evaluate(() => {
    const m = document.querySelector('.pop-menu[data-menu="plus"]');
    return !!m && !m.hidden;
  });

  // Held: grows by about 10 pt and lights up.
  const plus = await center(".plus-btn");
  await touch("touchStart", plus.x, plus.y);
  await page.waitForTimeout(350);
  const held = await scaleOf(".plus-btn");
  const glow = await page.evaluate(() => parseFloat(getComputedStyle(document.querySelector(".plus-btn .press-glow")).opacity));
  assert(held > 1.15, `a held glass button grows: scale ${held}`);
  assert(glow > 0.8, `a held glass button lights up: ${glow}`);
  await touch("touchEnd");
  await page.waitForTimeout(900);
  assert(await scaleOf(".plus-btn") === 1, "it springs back to its size");
  assert(await menuOpen(), "a tap on + still opens its menu");
  await page.evaluate(() => document.body.click());
  await page.waitForTimeout(100);

  // On a busy main thread (100 ms frames, as while a long reply streams on the Mac) it springs back
  // in the same time, not in slow motion: the springs run on the clock.
  await touch("touchStart", plus.x, plus.y);
  await page.waitForTimeout(350);
  await page.evaluate(() => {
    window.__jankUntil = performance.now() + 1500;
    const jank = () => {
      const t = performance.now();
      while (performance.now() - t < 100) { /* a busy frame */ }
      if (performance.now() < window.__jankUntil) requestAnimationFrame(jank);
    };
    requestAnimationFrame(jank);
  });
  await touch("touchEnd");
  await page.waitForTimeout(1100);
  const busyScale = await scaleOf(".plus-btn");
  await page.waitForTimeout(500);
  assert(busyScale === 1, `with 100 ms frames it is back to its size within a second: scale ${busyScale}`);
  await page.evaluate(() => document.body.click());
  await page.waitForTimeout(100);

  // Dragged far away: cancels, the menu stays shut.
  const wasOpen = await menuOpen();
  await touch("touchStart", plus.x, plus.y);
  await page.waitForTimeout(150);
  for (let i = 1; i <= 6; i++) { await touch("touchMove", plus.x + i * 40, plus.y - i * 20); await page.waitForTimeout(16); }
  await touch("touchEnd");
  await page.waitForTimeout(300);
  assert((await menuOpen()) === wasOpen, "releasing far from + does not toggle its menu");

  // The composer box: lights up and grows while held, like a glass button, and never leans; the
  // input takes focus. Once its text has focus it only lights up (iOS drops the Paste menu when the
  // caret's box changes).
  const box = await page.evaluate(() => {
    const r = document.querySelector(".composer-input").getBoundingClientRect();
    return { x: r.left + 20, y: r.top + r.height / 2 };
  });
  const holdBox = async () => {
    await touch("touchStart", box.x, box.y);
    await page.waitForTimeout(350);
    const held = {
      scale: await scaleOf(".composer-box"),
      glow: await page.evaluate(() => parseFloat(getComputedStyle(document.querySelector(".composer-box > .press-glow")).opacity)),
      translate: await page.evaluate(() => document.querySelector(".composer-box").style.translate),
    };
    await touch("touchEnd");
    await page.waitForTimeout(900);
    return held;
  };
  await page.evaluate(() => document.activeElement && document.activeElement.blur());
  const first = await holdBox();
  assert(first.scale > 1.02 && first.scale < 1.1, `a held composer box grows: scale ${first.scale}`);
  assert(first.glow > 0.8, `a held composer box lights up: ${first.glow}`);
  assert(first.translate.split(" ").every((v) => Math.abs(parseFloat(v) || 0) < 0.01), `the composer box does not lean: ${first.translate}`);
  assert(await scaleOf(".composer-box") === 1, "the composer box springs back");
  await touch("touchStart", box.x, box.y);
  await page.waitForTimeout(40);
  await touch("touchEnd");
  await page.waitForTimeout(900);
  assert(await page.evaluate(() => document.activeElement === document.querySelector(".composer-input")), "a tap on the composer box still focuses the input");
  const focused = await holdBox();
  assert(focused.scale === 1 && focused.glow > 0.8, `with its text focused the box only lights up: ${JSON.stringify(focused)}`);
  // A chip is a glass button too.
  const chipAt = await page.evaluate(() => {
    const r = document.querySelector(".tool-chip:not([hidden])").getBoundingClientRect();
    return { x: r.left + r.width / 2, y: r.top + r.height / 2 };
  });
  await touch("touchStart", chipAt.x, chipAt.y);
  await page.waitForTimeout(250);
  const chipHeld = await scaleOf(".tool-chip:not([hidden])");
  await touch("touchMove", chipAt.x + 200, chipAt.y - 200);
  await touch("touchEnd");
  await page.waitForTimeout(500);
  assert(chipHeld > 1.05, `a held chip grows: scale ${chipHeld}`);
  await page.waitForTimeout(700);
  // A finger that travels (selecting text) lets go at once.
  await touch("touchStart", box.x, box.y);
  await page.waitForTimeout(100);
  for (let i = 1; i <= 3; i++) { await touch("touchMove", box.x + i * 8, box.y); await page.waitForTimeout(16); }
  await page.waitForTimeout(600);
  const dragging = await scaleOf(".composer-box");
  await touch("touchEnd");
  assert(dragging < 1.005, `dragging inside the composer box lets go of the press: scale ${dragging}`);
  // WebKit's text interaction can swallow the end of a touch on the field (no pointerup or
  // pointercancel): the box must not stay lit. A touch elsewhere lets go at once, and a still finger
  // lets go on its own after the hold limit.
  await page.waitForTimeout(900);
  const lostDown = (x, y, id) => page.evaluate(({ x, y, id }) => {
    const el = document.elementFromPoint(x, y);
    el.dispatchEvent(new PointerEvent("pointerdown", { bubbles: true, pointerId: id, pointerType: "touch", clientX: x, clientY: y, isPrimary: true }));
  }, { x, y, id });
  const glowOf = () => page.evaluate(() => {
    const g = document.querySelector(".composer-box > .press-glow");
    return g ? parseFloat(getComputedStyle(g).opacity) : 0;
  });
  await lostDown(box.x, box.y, 901);
  await page.waitForTimeout(250);
  assert((await glowOf()) > 0.8, "a lost-touch press on the composer box lights it first");
  await lostDown(20, 300, 902);
  await page.evaluate(() => document.dispatchEvent(new PointerEvent("pointerup", { bubbles: true, pointerId: 902, pointerType: "touch" })));
  await page.waitForTimeout(900);
  assert((await glowOf()) < 0.02 && (await scaleOf(".composer-box")) === 1, "a touch elsewhere releases a press whose end was lost");
  await lostDown(box.x, box.y, 903);
  await page.waitForTimeout(1800);
  assert((await glowOf()) < 0.02 && (await scaleOf(".composer-box")) === 1, "a press whose end was lost lets go on its own");
  await page.evaluate(() => document.activeElement && document.activeElement.blur());

  // A row: lit after the delay while held, faded after release.
  const rowSel = ".checklist, .bpanel-row[data-open-board-msg], .live-area";
  const row = await page.evaluate((sel) => {
    const el = [...document.querySelectorAll(sel)].find((e) => {
      const r = e.getBoundingClientRect();
      return r.top > 80 && r.bottom < 640 && r.height > 10;
    });
    if (!el) return null;
    el.setAttribute("data-press-test", "");
    const r = el.getBoundingClientRect();
    return { x: r.left + 12, y: r.top + r.height / 2 };
  }, rowSel);
  if (row) {
    await touch("touchStart", row.x, row.y);
    await page.waitForTimeout(30);
    const early = await page.evaluate(() => document.querySelector("[data-press-test]").getAttribute("data-pressing"));
    await page.waitForTimeout(150);
    const late = await page.evaluate(() => document.querySelector("[data-press-test]").getAttribute("data-pressing"));
    await touch("touchEnd");
    await page.waitForTimeout(400);
    const after = await page.evaluate(() => document.querySelector("[data-press-test]").getAttribute("data-pressing"));
    assert(early === null && late === "row" && after === null, `a row lights after the scroll delay and clears: ${early} ${late} ${after}`);
  } else {
    console.log("press test: no row on screen, row check skipped");
  }
  await context.close();
  console.log("press test: PASSED");
}

(async () => {
  const outDir = process.argv[2] || path.join(os.tmpdir(), "swarm-web-shots");
  const { server, port } = await startServer();
  const baseUrl = `http://127.0.0.1:${port}`;
  const browser = await launchBrowser();
  try {
    if (process.env.ONLY) {
      const only = new Set(process.env.ONLY.split(",").map((s) => s.trim()).filter(Boolean));
      if (only.has("shots")) await runScreenshots(browser, baseUrl, outDir);
      if (only.has("mask")) await runComposerMaskTest(browser, baseUrl, outDir);
      if (only.has("geometry")) await runComposerGeometryTest(browser, baseUrl);
      if (only.has("panel")) await runComposerPanelTest(browser, baseUrl, outDir);
      if (only.has("working")) await runInitialWorkingTest(browser, baseUrl, outDir);
      if (only.has("pending")) await runPendingTrayTest(browser, baseUrl, outDir);
      if (only.has("interaction")) await runInteractionTests(browser, baseUrl);
      if (only.has("hwkb")) await runHardwareKeyboardTest(browser, baseUrl);
      if (only.has("complete")) await runCompleteTest(browser, baseUrl, outDir);
      if (only.has("voice")) await runVoiceInputTest(browser, baseUrl, outDir);
      if (only.has("streaming")) {
        await runStreamingTest(browser, baseUrl, { name: "iphone", platform: "ios", width: 393, height: 852 });
        await runStreamingTest(browser, baseUrl, { name: "ipad", platform: "ios", width: 1024, height: 1366 });
        console.log("streaming tests: ALL PASSED");
      }
      if (only.has("thinking")) await runThinkingTest(browser, baseUrl);
      if (only.has("failure")) await runFailureTest(browser, baseUrl);
      if (only.has("stop")) await runStopTest(browser, baseUrl, outDir);
      if (only.has("timeout")) await runPhaseTimeoutTest(browser, baseUrl);
      if (only.has("waitmodel")) await runWaitForModelTest(browser, baseUrl);
      if (only.has("window")) await runWindowTest(browser, baseUrl);
      if (only.has("progress")) await runProgressTest(browser, baseUrl, outDir);
      if (only.has("turn")) await runTurnTest(browser, baseUrl);
      if (only.has("board")) await runBoardTest(browser, baseUrl);
      if (only.has("switch")) await runChatSwitchTest(browser, baseUrl);
      if (only.has("focusswitch")) await runFocusSwitchTest(browser, baseUrl);
      if (only.has("agentstate")) await runAgentStateTest(browser, baseUrl);
      if (only.has("bloub")) await runBloubMotionTest(browser, baseUrl);
      if (only.has("agentname")) await runAgentNameTest(browser, baseUrl);
      if (only.has("agentmark")) await runAgentMarkTest(browser, baseUrl);
      if (only.has("agentid")) await runAgentIdTest(browser, baseUrl);
      if (only.has("turnsource")) await runTurnSourceTest(browser, baseUrl);
      if (only.has("tablestream")) await runTableStreamTest(baseUrl);
      if (only.has("blank")) await runBlankResyncTest(browser, baseUrl);
      if (only.has("checklist")) await runChecklistTest(browser, baseUrl);
      if (only.has("gap")) await runTurnGapTest(browser, baseUrl);
      if (only.has("imagebox")) await runImageBoxTest(browser, baseUrl, outDir);
      if (only.has("question")) await runQuestionTest(browser, baseUrl);
      if (only.has("press")) await runPressTest(browser, baseUrl);
      if (only.has("swipe")) await runSwipeQuoteTest(browser, baseUrl, outDir);
      if (only.has("boardpane")) await runBoardPaneTest(browser, baseUrl);
      if (only.has("math")) await runMathTest(browser, baseUrl, outDir);
      if (only.has("tables")) await runMobileTableTest(browser, baseUrl, outDir);
      if (only.has("artifacts")) await runRichArtifactsTest(browser, baseUrl, outDir);
      if (only.has("wheel")) await runWheelTest(browser, baseUrl);
      if (only.has("overscroll")) await runOverscrollDockTest(browser, baseUrl);
      if (only.has("scroll")) {
        await runWheelTest(browser, baseUrl);
        await runBulkStreamTest(browser, baseUrl);
        await runStreamingTest(browser, baseUrl, { name: "iphone", platform: "ios", width: 393, height: 852 });
        await runWindowTest(browser, baseUrl);
        await runBottomLayoutTest(browser, baseUrl);
        await runOverscrollDockTest(browser, baseUrl);
        await runTurnTest(browser, baseUrl);
      }
      return;
    }
    await runScreenshots(browser, baseUrl, outDir);
    await runComposerMaskTest(browser, baseUrl, outDir);
    await runComposerGeometryTest(browser, baseUrl);
    await runComposerPanelTest(browser, baseUrl, outDir);
    await runInitialWorkingTest(browser, baseUrl, outDir);
    await runPendingTrayTest(browser, baseUrl, outDir);
    await runInteractionTests(browser, baseUrl);
    await runHardwareKeyboardTest(browser, baseUrl);
    await runCompleteTest(browser, baseUrl, outDir);
    await runVoiceInputTest(browser, baseUrl, outDir);
    await runStreamingTest(browser, baseUrl, { name: "iphone", platform: "ios", width: 393, height: 852 });
    await runStreamingTest(browser, baseUrl, { name: "ipad", platform: "ios", width: 1024, height: 1366 });
    console.log("streaming tests: ALL PASSED");
    await runThinkingTest(browser, baseUrl);
    await runFailureTest(browser, baseUrl);
    await runStopTest(browser, baseUrl, outDir);
    await runPhaseTimeoutTest(browser, baseUrl);
    await runWaitForModelTest(browser, baseUrl);
    await runWindowTest(browser, baseUrl);
    await runBottomLayoutTest(browser, baseUrl);
    await runOverscrollDockTest(browser, baseUrl);
    await runCodeBlockTest(browser, baseUrl);
    await runImageBoxTest(browser, baseUrl, outDir);
    await runMathTest(browser, baseUrl, outDir);
    await runMobileTableTest(browser, baseUrl, outDir);
    await runRichArtifactsTest(browser, baseUrl, outDir);
    await runBoardTest(browser, baseUrl);
    await runChatSwitchTest(browser, baseUrl);
    await runAgentStateTest(browser, baseUrl);
    await runBloubMotionTest(browser, baseUrl);
    await runAgentNameTest(browser, baseUrl);
    await runAgentMarkTest(browser, baseUrl);
    await runTurnSourceTest(browser, baseUrl);
    await runTableStreamTest(baseUrl);
    await runBlankResyncTest(browser, baseUrl);
    await runChecklistTest(browser, baseUrl);
    await runTurnGapTest(browser, baseUrl);
    await runQuestionTest(browser, baseUrl);
    await runPressTest(browser, baseUrl);
    await runSwipeQuoteTest(browser, baseUrl, outDir);
    await runBoardPaneTest(browser, baseUrl);
    await runTurnTest(browser, baseUrl);
    await runWheelTest(browser, baseUrl);
    await runBulkStreamTest(browser, baseUrl);
  } finally {
    await browser.close();
    server.close();
  }
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
