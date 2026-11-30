#!/usr/bin/env node
// Every agent mark reads one state: AppModel.agentState (rules in Swarm/AgentStates.swift). This
// fails when a view or a page payload works a state out of a member row or a session summary on
// its own again, which is how the same agent ended up working in one place and idle in another.
// With swiftc on PATH (the build Mac), it also runs scripts/agent-states-tests.swift.
//
//   node scripts/agent-state-check.js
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

let swiftc = null;
try { swiftc = execFileSync("which", ["swiftc"], { encoding: "utf8" }).trim(); } catch (_) {}
if (!swiftc) { console.log("agent states tests: skipped (no swiftc)"); process.exit(0); }
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "agent-states-"));
fs.copyFileSync(path.join(__dirname, "agent-states-tests.swift"), path.join(tmp, "main.swift"));
const bin = path.join(tmp, "t");
execFileSync(swiftc, ["-o", bin, path.join(dir, "AgentStates.swift"), path.join(dir, "Models.swift"), path.join(tmp, "main.swift")], { stdio: "inherit" });
execFileSync(bin, { stdio: "inherit" });
