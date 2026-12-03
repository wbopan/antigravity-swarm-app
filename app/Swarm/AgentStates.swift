import Foundation

/// What a conversation or an agent is doing, shown as a mark on its icon.
enum AgentState: Hashable { case speaking, working, watching, asking, idle, stopped }

extension AgentState {
    /// From a swarm member row's `state` and `pose` (the runner's `swarm_detail`).
    init(member state: String, pose: String? = nil) {
        switch state {
        case "working": self = pose == "speaking" ? .speaking : .working
        case "asking": self = .asking
        case "waiting": self = pose == "watching" || pose == "parked" ? .watching : .idle
        default: self = .stopped
        }
    }

    /// Speaking, working, or watching: a background task, or parked until a wait or an alarm wakes it
    /// (the user: the same eyes scanning below); nil when it is doing none of these.
    static func live(pose: String?, working: Bool) -> AgentState? {
        switch pose {
        case "speaking" where working: return .speaking
        case "watching": return .watching
        case "parked" where !working: return .watching
        default: return working ? .working : nil
        }
    }

    /// The state and pose in the members' terms, which the web views read (`Bloub.js` motionOf,
    /// `board.js`). Every member, coordinator and look sent to a page goes through this.
    var wire: (state: String, pose: String) {
        switch self {
        case .speaking: ("working", "speaking")
        case .working: ("working", "")
        case .watching: ("waiting", "watching")
        case .asking: ("asking", "")
        case .stopped: ("stopped", "")
        case .idle: ("waiting", "")
        }
    }

    /// Short label for a member row.
    var label: String {
        switch self {
        case .speaking, .working: "Working"
        case .watching: "Watching"
        case .asking: "Asking"
        case .idle: "Idle"
        case .stopped: "Stopped"
        }
    }

    var isBusy: Bool { self == .working || self == .speaking }
}

/// The one place an agent's state is decided (the user, 2026-11-30: the same agent showed working in
/// the agent list and idle on its chip in the chat, because each place read a different copy).
///
/// A conversation's own runner reports its state in every `state` event, in the session list and in
/// its detail; that report is the truth and is kept here for every conversation, opened or not, in
/// the list or not (workers are not). A swarm's member rows carry a second copy made by the
/// coordinator's runner, which lags and does not see workers on other machines, so they only count
/// for what they alone know (stopped or killed) and for agents that have not reported yet.
/// Every view, native or web, asks `AppModel.agentState`, which asks this.
struct AgentStates: Equatable {
    struct Report: Hashable {
        var working: Bool
        var pose: String?
        var asking: Bool
    }

    private(set) var reports: [String: Report] = [:]
    /// The stream position of each report, where known: a snapshot fetched over HTTP (the list, a
    /// detail) that is older than an event already applied is left out.
    private var seqs: [String: Int] = [:]

    /// Records what conversation `id` says about itself. `seq` is the main machine's stream position
    /// it was true at (nil for events relayed from other machines, which count as newest).
    /// Returns whether anything changed.
    @discardableResult
    mutating func report(_ id: String, working: Bool, pose: String?, asking: Bool, seq: Int? = nil) -> Bool {
        if let seq {
            if let last = seqs[id], seq < last { return false }
            seqs[id] = seq
        }
        let r = Report(working: working, pose: pose?.isEmpty == true ? nil : pose, asking: asking)
        guard reports[id] != r else { return false }
        reports[id] = r
        return true
    }

    /// The runner restarted: its stream starts over, so earlier positions mean nothing.
    mutating func restartStream() { seqs.removeAll() }

    @discardableResult
    mutating func report(_ s: SessionSummary, seq: Int? = nil) -> Bool {
        report(s.id, working: s.working, pose: s.pose, asking: s.waitingOnYou, seq: seq)
    }

    /// The state of conversation `id`. `member` is its row in a swarm, if it is in one; `pinAsking` the
    /// chat list's pin of a worker that asked, which is all the app knows before either arrives.
    func state(_ id: String, member: (state: String, pose: String?)? = nil, pinAsking: Bool = false) -> AgentState? {
        // Archive only files an agent away, and a post or a message wakes it again: a conversation that
        // says it is in a turn is not stopped, whatever an older member row still says.
        if let member, member.state == "stopped" || member.state == "killed",
           !(reports[id].map { $0.working || $0.asking } ?? false) { return .stopped }
        if let r = reports[id] {
            if r.asking { return .asking }
            return AgentState.live(pose: r.pose, working: r.working) ?? .idle
        }
        if let member { return AgentState(member: member.state, pose: member.pose) }
        return pinAsking ? .asking : nil
    }
}
