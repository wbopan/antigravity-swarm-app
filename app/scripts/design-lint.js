#!/usr/bin/env node
// Agentix design-token lint (DESIGN.md). Fails when a view or style sheet writes its own radius or
// animation instead of a token, or when the two token files drift apart.
//
//   node scripts/design-lint.js
//
// - Style sheets (Web/*.css except tokens.css): a border-radius is a var(), a calc() of one, 0,
//   50%, 999px, inherit or a hairline mark under 4px. A transition names a --t-* token.
// - Style sheets: a one-shot animation (not `infinite`) also takes a --t-* token.
// - Swift (Swarm/*.swift except Theme.swift): no cornerRadius literal of 4 or more, no animation
//   curve with its own duration (use `Corner.*`, `Motion.*`), no Color(white:/red:) literal, no
//   hand-rolled glass or material (use `.glassControl`), no haptics.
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

// Token parity between tokens.css and Theme.swift.
const css = fs.readFileSync(path.join(web, "tokens.css"), "utf8");
const swift = fs.readFileSync(path.join(root, "Theme.swift"), "utf8");
const cssVar = (n) => { const m = new RegExp(`--${n}:\\s*([\\d.]+)(px|s)`).exec(css); return m && +m[1]; };
const swiftLet = (re) => { const m = re.exec(swift); return m && +m[1]; };
for (const k of ["card", "block", "tile", "row", "mark"]) {
  const a = cssVar(`r-${k}`), b = swiftLet(new RegExp(`static let ${k}: CGFloat = ([\\d.]+)`));
  if (a !== b) problems.push(`tokens: --r-${k} is ${a}, Corner.${k} is ${b}`);
}
for (const [k, n] of [["quick", "quick"], ["standard", "standard"], ["slow", "slow"]]) {
  const a = cssVar(`t-${k}`), b = swiftLet(new RegExp(`static let ${n} = Animation\\.\\w+\\(duration: ([\\d.]+)`));
  if (a !== b) problems.push(`tokens: --t-${k} is ${a}s, Motion.${n} is ${b}s`);
}
{
  const a = cssVar("pad-x"), b = swiftLet(/static let side: CGFloat = ([\d.]+)/);
  if (a !== b) problems.push(`tokens: --pad-x is ${a}, Space.side is ${b}`);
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
  console.error(`\n${problems.length} design-lint problem(s). Tokens: Swarm/Web/tokens.css and Swarm/Theme.swift; rules: DESIGN.md.`);
  process.exit(1);
}
console.log("design-lint: ok");
