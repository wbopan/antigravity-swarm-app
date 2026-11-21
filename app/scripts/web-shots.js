#!/usr/bin/env node
// Renders Swarm WebKit pages (app/Swarm/Web) with demo snapshots
// in light/dark across iPhone and Mac widths, and runs automated interaction
// tests (paste image compression, Enter steer / Shift+Enter newline / Cmd+Enter
// queue, fold persistence across incremental patch, and sticky bottom scroll).
//
//   node app/scripts/web-shots.js [output-dir]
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

const { chromium } = loadPlaywright();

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
    await page.waitForSelector(".composer-quote:not([hidden])", { timeout: 3000 });
    await page.waitForTimeout(120);
    await page.evaluate(() => {
      const target = document.querySelector(".agent-body li.task-item span:last-child") || document.querySelector(".agent-body p");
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

  // 3. Fold state survives incremental patch without losing open state
  const foldTrigger = page.locator(".fold-trigger").first();
  await foldTrigger.click();
  const foldId = await page.locator(".fold-block").first().getAttribute("data-fold-id");
  assert(await page.locator(`.fold-block[data-fold-id="${foldId}"]`).evaluate((el) => el.classList.contains("open")), "Fold opened");

  await page.evaluate(() => {
    window.SwarmChat.receive({
      type: "patch",
      sessionId: "demo-chat-1",
      state: "working",
      upsert: [{ id: "s10", ord: 10, kind: "agent", live: true, text: "Streaming update chunk 1..." }],
    });
  });
  await page.waitForTimeout(100);
  assert(await page.locator(`.fold-block[data-fold-id="${foldId}"]`).evaluate((el) => el.classList.contains("open")), "Fold stayed open after patch");

  // 4. Smart sticky bottom scroll: scrolling up prevents auto-scroll yank & shows jump button
  await page.evaluate(() => {
    const items = [];
    for (let i = 20; i < 45; i += 1) {
      items.push({ id: `pad-${i}`, ord: i, kind: "agent", text: `Paragraph ${i}\n\nLine two of message ${i} to ensure scrollable height.` });
    }
    window.SwarmChat.receive({ type: "patch", sessionId: "demo-chat-1", upsert: items });
  });
  await page.waitForTimeout(120);

  await page.evaluate(() => window.scrollTo(0, 0));
  await page.waitForTimeout(120);
  const yBefore = await page.evaluate(() => window.scrollY);
  assert(yBefore === 0, "Scrolled to top");
  const jumpVisible = await page.locator("#scroll-bottom").isVisible();
  assert(jumpVisible, "Jump-to-bottom glass button visible when scrolled up");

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

  // Click jump-to-bottom button -> re-sticks to bottom
  await page.click("#scroll-bottom");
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
    const time = cs(".inbox-time");
    return {
      bodySelect: body.userSelect,
      btnSelect: btn.userSelect,
      btnCursor: btn.cursor,
      agentSelect: agent.userSelect,
      agentCursor: agent.cursor,
      userSelect: user.userSelect,
      codeHeadSelect: codeHead.userSelect,
      composerSelect: composer.userSelect,
      timeNumeric: time.fontVariantNumeric,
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
  assert(styles.timeNumeric.includes("tabular-nums"), `inbox-time should use tabular-nums (got ${styles.timeNumeric})`);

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
      folders: ["/Users/you/Projects/swarm"],
      selectedFolder: "/Users/you/Projects/swarm",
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
      folders: ["/Users/you/Projects/swarm"],
      selectedFolder: "/Users/you/Projects/swarm",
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
  await page.evaluate(() => { document.querySelector(".composer-input").textContent = ""; });

  // 8. Selection floating Reply pill, Composer quote bar, blockquote send, UserBubble quote, & right-click Reply
  await page.goto(`${baseUrl}/index.html?demo=chat&platform=mac`, { waitUntil: "networkidle" });
  await page.waitForTimeout(200);
  await page.evaluate(() => { window.__swarmSent = []; });

  // Select text inside a visible agent element
  await page.evaluate(() => {
    const bodies = document.querySelectorAll(".agent-body");
    const p = bodies[bodies.length - 1].querySelector("p");
    p.scrollIntoView({ block: "center" });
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

  // Click floating Reply pill -> populates composer quote bar, clears selection, focuses composer
  await page.click("#selection-reply");
  await page.waitForSelector(".composer-quote:not([hidden])", { timeout: 3000 });
  const quoteBarText = await page.locator(".composer-quote-text").textContent();
  assert(quoteBarText.includes("Liquid Glass"), `Expected quoted text in composer bar, got "${quoteBarText}"`);
  const composerFocused = await page.evaluate(() => document.activeElement === document.querySelector(".composer-input"));
  assert(composerFocused, "Composer should be focused after clicking Reply");
  const selectionCollapsed = await page.evaluate(() => window.getSelection().isCollapsed);
  assert(selectionCollapsed, "Selection should clear after clicking Reply");

  // Type reply and submit with Enter -> standard Markdown blockquote + auto-clear quote bar
  await page.keyboard.type("Looks crisp!");
  await page.keyboard.press("Enter");
  const quotedSends = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "send"));
  assert(quotedSends.length === 1 && quotedSends[0].mode === "steer", "Quoted reply sent via Enter steer");
  assert(quotedSends[0].text.startsWith("> ") && quotedSends[0].text.includes("\n\nLooks crisp!"),
    `Expected Markdown blockquote format, got: ${JSON.stringify(quotedSends[0].text)}`);
  assert(await page.locator(".composer-quote").isHidden(), "Composer quote bar cleared after send");

  // Render that sent quoted message via patch -> UserBubble renders .user-quote above .user-text
  await page.evaluate((sentText) => {
    window.SwarmChat.receive({
      type: "patch",
      sessionId: "demo-chat-1",
      upsert: [{ id: "s-quoted-1", ord: 100, kind: "user", text: sentText }],
    });
  }, quotedSends[0].text);
  await page.waitForSelector(".user-quote-text", { timeout: 3000 });
  await page.waitForTimeout(100);
  const bubbleQuote = await page.locator(".user-quote-text").last().textContent();
  const bubbleBody = await page.locator(".block-user .user-text").last().textContent();
  assert(bubbleQuote.includes("Liquid Glass") && bubbleBody === "Looks crisp!",
    `Expected split quote/body in UserBubble (quote="${bubbleQuote}", body="${bubbleBody}")`);

  // Right-click message bubble -> Liquid Glass context menu with Reply -> populates composer quote
  await page.locator(".block-user .user-text").last().click({ button: "right" });
  await page.waitForSelector("#msg-context-menu:not([hidden])", { timeout: 3000 });
  await page.click('#msg-context-menu [data-ctx-action="reply"]');
  await page.waitForSelector(".composer-quote:not([hidden])", { timeout: 3000 });
  assert((await page.locator(".composer-quote-text").textContent()) === "Looks crisp!",
    "Context menu Reply quoted the clicked message");

  // 9. Both iOS Home (393px) and Mac Home consistently show Composer model pill with no overflow
  await page.setViewportSize({ width: 393, height: 852 });
  await page.goto(`${baseUrl}/index.html?demo=home&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(150);
  assert(await page.locator("[data-slot='model']").isVisible(), "iOS Home must show Composer model pill");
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
  assert(await page.locator("[data-slot='model']").isVisible(), "Mac Home must show Composer model pill");

  // 10. Model and effort are separate choices: switching model keeps the effort, effort is its own submenu
  assert((await page.innerText(".model-pill")).includes("Gemini 4 Neon") , "Pill shows the model name");
  await page.click(".model-pill");
  const families = await page.$$eval("[data-pick-family]", (els) => els.map((e) => e.innerText.trim()));
  assert(!families.some((f) => /\((Low|Medium|High|XHigh)\)/.test(f)), `Model list has no effort variants: ${families}`);
  await page.click("[data-effort-toggle]");
  assert(await page.locator(".effort-menu").isVisible(), "Effort submenu opens on Mac");
  await page.click('[data-pick-effort="gemini-4-neon-xhigh"]');
  await page.click(".model-pill");
  await page.locator("[data-pick-family]", { hasText: "Claude Opus 5.5" }).click();
  const picks = await page.evaluate(() => (window.__swarmSent || []).filter((m) => m.action === "setModel").map((m) => m.model));
  assert(picks.join() === "gemini-4-neon-xhigh,claude-opus-5-5-high", `Effort carries over to the nearest one (got ${picks})`);
  await page.setViewportSize({ width: 393, height: 852 });
  await page.goto(`${baseUrl}/index.html?demo=home&platform=ios`, { waitUntil: "networkidle" });
  await page.waitForTimeout(150);
  await page.click(".model-pill");
  assert(await page.locator(".effort-seg").isVisible(), "iPhone shows effort inline");
  const menuBox = await page.locator(".model-menu").boundingBox();
  assert(menuBox.x >= 0 && menuBox.x + menuBox.width <= 393, `Model menu fits the iPhone width: ${JSON.stringify(menuBox)}`);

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

  // 13. A member's name in inline code links to that member; other code stays code.
  await page.evaluate(() => {
    window.__swarmSent = [];
    window.SwarmChat.receive({ type: "setSession", sessionId: "refs", state: "idle", hasOlder: false,
      members: [{ name: "train-eval", conversation: "conv-train", state: "idle" }],
      items: [{ id: "r1", ord: 1, kind: "agent", ts: 1763700000, text: "Ask `train-eval` about `foo.py`." }] });
  });
  await page.waitForTimeout(100);
  const refs = await page.evaluate(() => ({ links: [...document.querySelectorAll(".agent-body .member-ref")].map((e) => e.textContent),
    codes: [...document.querySelectorAll(".agent-body code")].map((e) => e.textContent) }));
  assert(refs.links.join() === "train-eval" && refs.codes.join() === "foo.py", `Member refs: ${JSON.stringify(refs)}`);
  await page.click(".agent-body .member-ref");
  const opened = await page.evaluate(() => window.__swarmSent.filter((m) => m.action === "openMember").map((m) => m.sessionId));
  assert(opened.join() === "conv-train", `Tapping a member ref opens it: ${opened}`);

  // 14. Hide Finished Thinking: in a running turn a thought between two tool runs is finished and hidden;
  // only a thought that is the very last item (thinking now) shows.
  const thoughtRows = async (items) => page.evaluate((items) => {
    window.SwarmChat.receive({ type: "setSession", sessionId: `think-${items.length}`, state: "working", working: true, hasOlder: false, items });
    const has = (id) => Boolean(document.querySelector(`[data-open-step='${id}']`));
    return has("th1") + "/" + has("th2");
  }, items);
  const tool = (id, ord) => ({ id, ord, kind: "tool", ts: 1763700000 + ord, tool: { name: "read_file", verb: "Read", icon: "description", summary: "a.txt", status: "done" } });
  const base = [{ id: "u", ord: 1, kind: "user", ts: 1763700000, text: "go" }, tool("t1", 2),
    { id: "th1", ord: 3, kind: "thought", ts: 1763700003, text: "Mid-run thought" }, tool("t2", 4)];
  const midOnly = await thoughtRows(base);
  assert(midOnly === "false/false", `A thought between tool runs is hidden while running (got ${midOnly})`);
  const withNow = await thoughtRows(base.concat([{ id: "th2", ord: 5, kind: "thought", ts: 1763700005, text: "Thinking right now" }]));
  assert(withNow === "false/true", `Only the current thought shows (got ${withNow})`);

  // 11. A wide Markdown table never scrolls sideways: it wraps on a wide screen and becomes cards on an iPhone.
  const wideTable = "| 模型 | 总步数 | 重复遍数 | 失败率 | 单步风险 | 同题配对 | 备注 |\n|---|---:|---:|---:|---:|---|---|\n| 实验 A（`run-01`） | 641 | **2.0 遍** | **9.1%** (3/33) | 0.46 | `+0.032`（反超） | 推荐 |";
  for (const [platform, width, cards] of [["ios", 393, true], ["mac", 980, false]]) {
    await page.setViewportSize({ width, height: 852 });
    await page.goto(`${baseUrl}/index.html?demo=chat&platform=${platform}`, { waitUntil: "networkidle" });
    await page.waitForTimeout(150);
    await page.evaluate((text) => SwarmChat.receive({ type: "patch", sessionId: SwarmChat.getState().sessionId,
      upsert: [{ id: "wide-table", ord: 99999999, kind: "agent", ts: 1763709999, text }] }), wideTable);
    await page.waitForTimeout(150);
    const t = await page.evaluate(() => {
      const wrap = [...document.querySelectorAll(".md-table-wrap")].pop();
      const cell = wrap.querySelector("td:nth-child(4)");
      return { overflow: wrap.scrollWidth - wrap.clientWidth, cards: getComputedStyle(wrap.querySelector("thead")).display === "none",
        label: getComputedStyle(cell, "::before").content, lines: cell.children.length };
    });
    assert(t.overflow <= 0, `${platform} ${width}px: table scrolls sideways by ${t.overflow}px`);
    assert(t.cards === cards, `${platform} ${width}px: table ${cards ? "should" : "should not"} be cards`);
    if (cards) assert(t.label === '"失败率"' && t.lines === 1, `Card line is "column  value" in one piece: ${JSON.stringify(t)}`);
  }

  await page.close();
  assert(errors.length === 0, `Interaction test errors:\n${errors.join("\n")}`);
  console.log("interaction tests: ALL PASSED");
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

(async () => {
  const outDir = process.argv[2] || path.join(os.tmpdir(), "swarm-web-shots");
  const { server, port } = await startServer();
  const baseUrl = `http://127.0.0.1:${port}`;
  const browser = await launchBrowser();
  try {
    await runScreenshots(browser, baseUrl, outDir);
    await runInteractionTests(browser, baseUrl);
  } finally {
    await browser.close();
    server.close();
  }
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
