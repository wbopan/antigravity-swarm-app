// Unit tests for AgentStates, the one source of every agent's mark. Run by scripts/agent-state-check.js,
// which compiles this with Swarm/AgentStates.swift and Swarm/Models.swift.
import Foundation

var failures = 0
func check(_ cond: Bool, _ what: String, line: Int = #line) {
    if !cond { failures += 1; print("FAIL line \(line): \(what)") }
}

func summary(_ id: String, working: Bool, pose: String? = nil, waiting: Bool = false) -> SessionSummary {
    SessionSummary(id: id, title: id, role: "worker", working: working, pose: pose, waitingOnYou: waiting,
                   updated: 0, preview: "")
}

// The agent's own report wins over its member row, which the coordinator's runner makes and which
// lags (the 1129 case: the list said working, the chat chip said idle).
var s = AgentStates()
s.report(summary("w", working: true))
check(s.state("w", member: ("waiting", nil)) == .working, "own report beats a stale member row")
s.report(summary("w", working: false))
check(s.state("w", member: ("working", nil)) == .idle, "a finished agent is idle even if its row still says working")

// Stopped or killed only the member row knows.
check(s.state("w", member: ("stopped", nil)) == .stopped, "stopped member")
check(s.state("w", member: ("killed", nil)) == .stopped, "killed member")

// Nothing reported yet: the row, then a chat-list pin that asked, then nothing.
check(s.state("x", member: ("working", "speaking")) == .speaking, "row before any report")
check(s.state("x", member: ("waiting", "watching")) == .watching, "watching row")
check(s.state("y", pinAsking: true) == .asking, "pin that asked")
check(s.state("z") == nil, "unknown")

// Poses.
s.report(summary("p", working: true, pose: "speaking"))
check(s.state("p") == .speaking, "speaking")
s.report(summary("p", working: false, pose: "parked"))
check(s.state("p") == .watching, "parked reads as watching")
s.report(summary("p", working: false, pose: "watching"))
check(s.state("p") == .watching, "watching")
s.report(summary("p", working: false, waiting: true))
check(s.state("p", member: ("waiting", nil)) == .asking, "asking from its own report")

// An HTTP snapshot older than an event already applied is left out; a restart resets positions.
var q = AgentStates()
q.report(summary("a", working: true), seq: 10)
check(!q.report(summary("a", working: false), seq: 9), "older snapshot ignored")
check(q.state("a") == .working, "still working after older snapshot")
check(q.report(summary("a", working: false)), "relayed event (no seq) applies")
check(q.state("a") == .idle, "relayed event applied")
q.restartStream()
check(q.report(summary("a", working: true), seq: 1), "after restart a low seq applies")

// The page sees the same state through `wire`, and reading it back gives the same state.
for st in [AgentState.speaking, .working, .watching, .asking, .idle, .stopped] {
    check(AgentState(member: st.wire.state, pose: st.wire.pose) == st, "wire round trip \(st)")
}

if failures > 0 { print("agent states: \(failures) FAILED"); exit(1) }
print("agent states: PASSED")
