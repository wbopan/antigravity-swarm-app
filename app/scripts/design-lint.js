#!/usr/bin/env node
// Agentix design-token lint (DESIGN.md). Fails when a view or style sheet writes its own radius or
// animation instead of a token, or when the two token files drift apart.
//
//   node apps/swarm/ios/scripts/design-lint.js
//
// - Style sheets (Web/*.css except tokens.css): a border-radius is a var(), a calc() of one, 0,
//   50%, 999px, inherit or a hairline mark under 4px. A transition names a --t-* token.
// - Style sheets: a one-shot animation (not `infinite`) also takes a --t-* token.
// - Style sheets: a `position: fixed` box hangs from --vp-w / --vp-h (Web/viewport.js), never from
//   `right:`, `bottom:` or `inset:` (WebKit places fixed boxes by a viewport rect that lags a resize;
//   see the .composer-dock comment in app.css).
// - Swift (Swarm/*.swift except Theme.swift): no cornerRadius literal of 4 or more, no animation
//   curve with its own duration (use `Corner.*`, `Motion.*`), no Color(white:/red:) literal, no
//   hand-rolled glass or material (use `.glassControl`), no haptics.
// - One mark per agent (DESIGN.md "Agent marks"): outside Icons.swift, AppModel.swift and IconPicker.swift
//   no Swift file makes a mark itself (`Looks.session(`, `Looks.members(`, `Look(shape:/hex:`,
//   `IconPalette.auto/hash/start`); it asks `AppModel.look(of:)` or `looks(of:)`. No page script
//   carries the palette or hashes a name into a color: the app sends every mark.
// - Agents named in text (DESIGN.md "Agent marks"): text that can hold an agent's @id (a post, its
//   title, an activity line, a preview, a tool row's words) never reaches the screen raw. Native views
//   pass it through `model.agentText(...)` (or `agentNames` for a string-only place); pages through
//   `agentTextHtml` / Markdown, never `esc(...)` alone. Inline code stays literal (no chip inside).
// - tokens.css and Theme.swift agree on every radius, duration and the side margin.
// A line that must keep a literal says why with `design-lint: allow (reason)`.
const fs = require("fs"), path = require("path");
const root = path.resolve(__dirname, "../Swarm");
const web = path.join(root, "Web");
const problems = [];
const report = (file, n, line, why) => problems.push(`${path.relative(root, file)}:${n}: ${why}\n    ${line.trim()}`);

for (const name of fs.readdirSync(web).filter((f) => f.endsWith(".css") && f !== "tokens.css")) {
  const file = path.join(web, name);
  fs.readFileSync(file, "utf8").split("\n").forEach((line, i) => {
    if (line.includes("design-lint: allow")) return;
    for (const m of line.matchAll(/border(?:-(?:top|bottom)-(?:left|right))?-radius:\s*([^;}]+)/g)) {
      if (/var\(--/.test(m[1])) continue;
      const bad = m[1].trim().split(/\s+/).filter((v) => {
        if (/^(0|50%|999px|inherit|initial)$/.test(v)) return false;
        const px = /^([\d.]+)px$/.exec(v);
        return !(px && +px[1] < 4);
      });
      if (bad.length) report(file, i + 1, line, `radius ${bad.join(" ")}: use a --r-* token from tokens.css`);
    }
    const t = /(transition|animation)[a-z-]*:\s*([^;}]+)/.exec(line);
    if (t && !/infinite/.test(t[2]) && /(^|[\s,(])[\d.]*[1-9][\d.]*m?s\b/.test(t[2].replace(/var\([^)]*\)/g, "")))
      report(file, i + 1, line, `${t[1]} duration: use --t-quick, --t-standard or --t-slow`);
  });
}

// Fixed boxes: no `right:` / `bottom:` / `inset:` (see the .composer-dock comment in app.css).
for (const name of fs.readdirSync(web).filter((f) => f.endsWith(".css"))) {
  const file = path.join(web, name);
  const text = fs.readFileSync(file, "utf8");
  for (const m of text.matchAll(/([^{}]*)\{([^{}]*)\}/g)) {
    const body = m[2];
    if (!/position:\s*fixed/.test(body) || body.includes("design-lint: allow")) continue;
    const bad = /(?:^|[;\s{])(right|bottom|inset):/.exec(body);
    if (bad) {
      const n = text.slice(0, m.index + m[0].indexOf(bad[0])).split("\n").length;
      report(file, n, `${m[1].trim().split("\n").pop()} { ${bad[1]}: … }`, `fixed box with \`${bad[1]}:\`: place it with top: calc(var(--vp-h) - <its height>), width: var(--vp-w) (WebKit's fixed viewport lags a resize)`);
    }
    const below = /top:\s*var\(--vp-h/.exec(body);
    if (below) {
      const n = text.slice(0, m.index + m[0].indexOf(below[0])).split("\n").length;
      report(file, n, `${m[1].trim().split("\n").pop()} { top: var(--vp-h) }`, "fixed box laid out below the screen and moved up: WebKit cuts its Liquid Glass off at the bottom safe area; use top: calc(var(--vp-h) - <its height>)");
    }
  }
}

for (const name of fs.readdirSync(root).filter((f) => f.endsWith(".swift") && f !== "Theme.swift")) {
  const file = path.join(root, name);
  fs.readFileSync(file, "utf8").split("\n").forEach((line, i) => {
    if (line.includes("design-lint: allow")) return;
    for (const m of line.matchAll(/cornerRadius:\s*([\d.]+)\b/g))
      if (+m[1] >= 4) report(file, i + 1, line, `cornerRadius ${m[1]}: use Corner.*`);
    if (/\.(easeOut|easeIn|easeInOut|snappy|smooth|bouncy|spring|interactiveSpring)\((duration|response):\s*[\d.]*[1-9]/.test(line))
      report(file, i + 1, line, "animation with its own timing: use Motion.*");
    if (/\bColor\((white|red|hue):\s*[\d.]/.test(line))
      report(file, i + 1, line, "color literal: use a system color or a named Color in Theme.swift");
    if (/\.glassEffect\(|\.(ultraThin|thin|regular|thick|ultraThick)Material\b/.test(line))
      report(file, i + 1, line, "hand-rolled glass or material: use .glassControl(shape) (or RoundIcon)");
    if (/FeedbackGenerator|\.sensoryFeedback\(/.test(line))
      report(file, i + 1, line, "haptics: Agentix presses have none (DESIGN.md)");
  });
}

// One mark per agent: only AppModel.look(of:) / looks(of:) decide an agent's mark.
const MARK_OWNERS = new Set(["Icons.swift", "AppModel.swift", "IconPicker.swift"]);
for (const name of fs.readdirSync(root).filter((f) => f.endsWith(".swift") && !MARK_OWNERS.has(f))) {
  const file = path.join(root, name);
  fs.readFileSync(file, "utf8").split("\n").forEach((line, i) => {
    if (line.includes("design-lint: allow") || /^\s*\/\//.test(line)) return;
    const m = /Looks\.(?:session|members)\(|\bLook\((?:shape|hex|face):|IconPalette\.(?:auto|hash|start)\b/.exec(line);
    if (m) report(file, i + 1, line, `\`${m[0]}\` makes an agent's mark here: use model.look(of: conversationID) or model.looks(of: swarm)`);
  });
}
for (const name of fs.readdirSync(web).filter((f) => f.endsWith(".js") && f !== "bloub-data.js")) {
  const file = path.join(web, name);
  fs.readFileSync(file, "utf8").split("\n").forEach((line, i) => {
    if (line.includes("design-lint: allow")) return;
    const m = /metroColor|IconPalette|#E63329|#ED70A6|#0099D4/i.exec(line);
    if (m) report(file, i + 1, line, `\`${m[0]}\`: the page never makes an agent's mark; draw the shape/face/color the app sent (members, agentLooks)`);
  });
}

// Agents named in text: no raw @id path. A Text of a post, an activity, a preview or a tool row's
// words goes through model.agentText; a page escapes such text with agentTextHtml, not esc.
{
  const swiftRaw = /\bText\(\s*(?:verbatim:\s*)?(?:plain\()?\s*(?:\w+\.)?(activity|doing|lastPost[\w.]*|post\.(?:text|title)|preview|statusLine\([^)]*\))\b/;
  for (const name of fs.readdirSync(root).filter((f) => f.endsWith(".swift"))) {
    const file = path.join(root, name);
    fs.readFileSync(file, "utf8").split("\n").forEach((line, i) => {
      if (line.includes("design-lint: allow")) return;
      const m = swiftRaw.exec(line);
      if (m) report(file, i + 1, line, `\`${m[0]}\` shows text that can hold an agent's @id raw: use model.agentText(text, size:) (mark and name)`);
    });
  }
  const webRaw = /\besc\(\s*(act|detail|line|title|s\.preview|post\.(?:text|title)|p\.(?:text|title)|t\.detail|text)\s*\)/;
  for (const name of ["app.js", "board.js"]) {
    const file = path.join(web, name);
    fs.readFileSync(file, "utf8").split("\n").forEach((line, i) => {
      if (line.includes("design-lint: allow")) return;
      const m = webRaw.exec(line);
      if (m) report(file, i + 1, line, `\`${m[0]}\` escapes text that can hold an agent's @id: use agentTextHtml(...) so the agent shows as its chip`);
    });
  }
  const app = fs.readFileSync(path.join(web, "app.js"), "utf8");
  if (/SwarmMarkdown\.inlineCode\s*=/.test(app))
    problems.push("Web/app.js: SwarmMarkdown.inlineCode is set: inline code stays literal, never a chip (an agent quotes an id there on purpose)");
}

// Token parity between tokens.css and Theme.swift.
const css = fs.readFileSync(path.join(web, "tokens.css"), "utf8");
const swift = fs.readFileSync(path.join(root, "Theme.swift"), "utf8");
const cssVar = (n) => { const m = new RegExp(`--${n}:\\s*([\\d.]+)(px|s)`).exec(css); return m && +m[1]; };
const swiftLet = (re) => { const m = re.exec(swift); return m && +m[1]; };
for (const k of ["card", "block", "tile", "row", "mark"]) {
  const a = cssVar(`r-${k}`), b = swiftLet(new RegExp(`static let ${k}: CGFloat = ([\\d.]+)`));
  if (a !== b) problems.push(`tokens: --r-${k} is ${a}, Corner.${k} is ${b}`);
}
for (const [k, n] of [["quick", "quick"], ["standard", "standard"], ["slow", "slow"], ["leave", "leave"], ["arrive", "arrive"]]) {
  const a = cssVar(`t-${k}`), b = swiftLet(new RegExp(`static let ${n} = Animation\\.\\w+\\(duration: ([\\d.]+)`));
  if (a !== b) problems.push(`tokens: --t-${k} is ${a}s, Motion.${n} is ${b}s`);
}
for (const k of ["leave", "arrive", "wait"]) {
  const a = cssVar(`t-${k}`), b = swiftLet(new RegExp(`static let ${k}${k === "wait" ? "" : "Time"}: TimeInterval = ([\\d.]+)`));
  if (a !== b) problems.push(`tokens: --t-${k} is ${a}s, Motion.${k}${k === "wait" ? "" : "Time"} is ${b}s`);
}
{
  const a = cssVar("pad-x"), b = swiftLet(/static let side: CGFloat = ([\d.]+)/);
  if (a !== b) problems.push(`tokens: --pad-x is ${a}, Space.side is ${b}`);
}
{
  const a = cssVar("edge-swipe"), b = swiftLet(/static let edgeSwipe: CGFloat = ([\d.]+)/);
  if (a !== b) problems.push(`tokens: --edge-swipe is ${a}, Space.edgeSwipe is ${b}`);
}

// Mac type: every --font-* in app.css's Mac block is the iPhone size times 0.8, rounded, like Font.ui.
{
  const app = fs.readFileSync(path.join(web, "app.css"), "utf8");
  const block = (re) => { const m = re.exec(app); return m ? m[1] : ""; };
  const sizes = (b) => Object.fromEntries([...b.matchAll(/--(font-[a-z]+):\s*(?:calc\()?([\d.]+)px/g)].map((m) => [m[1], +m[2]]));
  const phone = sizes(block(/:root\s*\{([\s\S]*?)\n\}/)), mac = sizes(block(/html\[data-platform="mac"\]\s*\{([\s\S]*?)\n\}/));
  for (const [k, v] of Object.entries(phone))
    if (k in mac && mac[k] !== Math.round(v * 0.8)) problems.push(`tokens: Mac --${k} is ${mac[k]}px, Font.ui gives ${Math.round(v * 0.8)}px (iPhone ${v} x 0.8)`);
}

if (problems.length) {
  console.error(problems.join("\n"));
  console.error(`\n${problems.length} design-lint problem(s). Tokens: Swarm/Web/tokens.css and Swarm/Theme.swift; rules: apps/swarm/ios/DESIGN.md.`);
  process.exit(1);
}
console.log("design-lint: ok");
