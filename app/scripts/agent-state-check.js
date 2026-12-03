#!/usr/bin/env node
// Every agent mark reads one state: AppModel.agentState (rules in Swarm/AgentStates.swift). This
// fails when a view or a page payload works a state out of a member row or a session summary on
// its own again, which is how the same agent ended up working in one place and idle in another.
// It also checks that every place names an agent by its label, never its id (see NAME_RULES).
// With swiftc on PATH (the build Mac), it also runs scripts/agent-states-tests.swift and
// scripts/palette-rank-tests.swift.
//
//   node apps/swarm/ios/scripts/agent-state-check.js
"use strict";
const fs = require("fs");
const path = require("path");
const os = require("os");
const { execFileSync } = require("child_process");

const dir = path.resolve(__dirname, "../Swarm");
// Where state may be read from the raw copies: the store and its feeders, and structural uses
// (a member that is gone: archived in the menu, laid out gray in Looks).
const ALLOWED = new Set(["AgentStates.swift", "AppModel.swift", "Models.swift", "API.swift"]);
const RULES = [
  [/AgentState\((member|session):/, "build AgentState from a row: ask model.agentState"],
  [/AgentState\.live\(/, "derive a live state: ask model.agentState"],
  [/\.state\s*[!=]=\s*"(working|asking|waiting)"/, "compare a member's raw state: ask model.agentState"],
  [/"state":\s*(m|member)\.state\b/, "send a member's raw state to a page: use serializeMember(state:)"],
  [/(\bsummary|\bcoord|\bs|\$0)\??\.(working|waitingOnYou)\s*(==|\?|\|\||&&|\))/, "read a session's working flag for a mark: ask model.agentState"],
  [/state:\s*nil\b/, "draw an agent without its state"],
];
const EXEMPT_LINES = [
  // Looks: stopped members take their first color and shape (layout, not a mark).
  /let isAlive = \{ \(m: Member\) in AgentState\(member: m\.state\) != \.stopped \}/,
];
const problems = [];
for (const f of fs.readdirSync(dir).filter((f) => f.endsWith(".swift"))) {
  if (ALLOWED.has(f)) continue;
  fs.readFileSync(path.join(dir, f), "utf8").split("\n").forEach((line, i) => {
    if (/^\s*\/\//.test(line) || EXEMPT_LINES.some((re) => re.test(line))) return;
    for (const [re, why] of RULES) if (re.test(line)) problems.push(`${f}:${i + 1}: ${why}\n    ${line.trim()}`);
  });
}
if (problems.length) {
  console.error(`agent state check: ${problems.length} place(s) work out a state on their own:\n` + problems.join("\n"));
  process.exit(1);
}
console.log("agent state lint: PASSED");

// Every agent is called by one name: Member.label (the user's rename, the board's name, its brief title,
// and only then its id), AppModel.agentLabel for an id alone, `label` on pages. the user never knows the
// ids, and banners, map labels and mentions showed them (2026-11-30). This fails when a view shows a
// member's id (`name`) or a runner-made title (which carries the id) as text again.
const NAME_RULES = [
  [/\b(Text|Button|Label)\((m|member|w|worker)\.name\b(?!\s*[!=]=)/, "show a member's id: use .label"],
  [/\\\((m|member|item|w)\.(name|agent)\)( [a-z]|"\))/, "put a member's id in copy: use .label or model.agentLabel"],
  [/Text\([^)]*\b(item|primary)\.title\b/, "show the runner's attention title (it names the agent by id): use attentionTitle"],
];
const WEB_NAME_RULES = [
  [/>\$\{(k\.|kit\(\)\.)?esc\((m|member|nd|it|who)\.name\)\}</, "show a member's id as text: use .label"],
  [/aria-label="\$\{(k\.)?esc\((m|member|nd)\.name\)\}"/, "read a member's id aloud: use .label"],
  [/(title|insert)\s*=\s*`@\$\{it\.name\}/, "complete a member by its id: show and insert its label"],
  [/labelLines\(nm\b/, "size a map label from the id: use the member's label"],
];
const nameProblems = [];
for (const f of fs.readdirSync(dir).filter((f) => f.endsWith(".swift"))) {
  if (f === "Models.swift" || f === "AppModel.swift") continue;
  fs.readFileSync(path.join(dir, f), "utf8").split("\n").forEach((line, i) => {
    if (/^\s*\/\//.test(line)) return;
    for (const [re, why] of NAME_RULES) if (re.test(line)) nameProblems.push(`${f}:${i + 1}: ${why}\n    ${line.trim()}`);
  });
}
const web = path.join(dir, "Web");
for (const f of fs.readdirSync(web).filter((f) => f.endsWith(".js"))) {
  fs.readFileSync(path.join(web, f), "utf8").split("\n").forEach((line, i) => {
    if (/^\s*\/\//.test(line)) return;
    for (const [re, why] of WEB_NAME_RULES) if (re.test(line)) nameProblems.push(`Web/${f}:${i + 1}: ${why}\n    ${line.trim()}`);
  });
}
if (nameProblems.length) {
  console.error(`agent name check: ${nameProblems.length} place(s) show an agent's id:\n` + nameProblems.join("\n"));
  process.exit(1);
}
console.log("agent name lint: PASSED");

let swiftc = null;
try { swiftc = execFileSync("which", ["swiftc"], { encoding: "utf8" }).trim(); } catch (_) {}
if (!swiftc) { console.log("agent states tests: skipped (no swiftc)"); process.exit(0); }
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "agent-states-"));
fs.copyFileSync(path.join(__dirname, "agent-states-tests.swift"), path.join(tmp, "main.swift"));
const bin = path.join(tmp, "t");
execFileSync(swiftc, ["-o", bin, path.join(dir, "AgentStates.swift"), path.join(dir, "Models.swift"), path.join(tmp, "main.swift")], { stdio: "inherit" });
execFileSync(bin, { stdio: "inherit" });

// The command center's order (Swarm/PaletteRank.swift).
const rankTmp = fs.mkdtempSync(path.join(os.tmpdir(), "palette-rank-"));
fs.copyFileSync(path.join(__dirname, "palette-rank-tests.swift"), path.join(rankTmp, "main.swift"));
const rankBin = path.join(rankTmp, "t");
execFileSync(swiftc, ["-o", rankBin, path.join(dir, "PaletteRank.swift"), path.join(dir, "Fuzzy.swift"), path.join(rankTmp, "main.swift")], { stdio: "inherit" });
execFileSync(rankBin, { stdio: "inherit" });

// Your message never shows twice once its saved copy lands (SessionDetail.dropEchoes).
const echoTmp = fs.mkdtempSync(path.join(os.tmpdir(), "echo-"));
fs.copyFileSync(path.join(__dirname, "echo-tests.swift"), path.join(echoTmp, "main.swift"));
const echoBin = path.join(echoTmp, "t");
execFileSync(swiftc, ["-o", echoBin, path.join(dir, "Models.swift"), path.join(echoTmp, "main.swift")], { stdio: "inherit" });
execFileSync(echoBin, { stdio: "inherit" });
