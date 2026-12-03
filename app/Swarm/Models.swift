import Foundation

/// One conversation as the runner lists it.
/// A worker pinned under its coordinator in the chat list; the name shows before the swarm loads.
struct PinnedWorker: Codable, Hashable, Sendable {
    var id: String
    var name: String
    /// Its own unread state: set when it rests after a board post or a reply (no push, no badge).
    var unreadAt: Double? = nil
    var readAt: Double? = nil
    /// It asked a question that waits on you.
    var asking: Bool? = nil
}

struct SessionSummary: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var cwd: String?
    var role: String
    var source: String?
    var swarm: String?
    var working: Bool
    /// What the avatar shows: speaking, working, watching, parked or idle (`Session.pose` in the runner).
    var pose: String? = nil
    var waitingOnYou: Bool
    var pinned: Bool?
    /// When it was pinned: pinned chats keep this order, new messages never move them (0 for old pins).
    var pinnedAt: Double? = nil
    var section: String?
    var updated: Double
    var sortAt: Double? = nil
    var unreadAt: Double? = nil
    var readAt: Double? = nil
    var preview: String
    var model: String?
    var members: Int?
    /// Subagents it started that are at work now. A chat leading no board has `members` 0, so this is
    /// what tells the app to load its overview, where they show (2026-12-01).
    var subagents: Int? = nil
    /// The bloub mark picked by hand (shape, face, color); nil means the app picks (`Looks`).
    var shape: String?
    var face: String?
    var color: String?
    /// The color the runner gave this member when it first appeared, kept for good.
    var autoColor: String?
    /// Workers pinned under this coordinator in the chat list, in pin order (the runner keeps them, so
    /// every device shows the same).
    var pinnedWorkers: [PinnedWorker]? = nil

    /// Started inside another agent's tool call (agy's invoke_subagent): opened read-only, never pinned.
    var subagent: Bool? = nil

    var isWorker: Bool { role == "worker" }
    var isSubagent: Bool { subagent == true }
    var isPinned: Bool { pinned ?? false }

    /// Stable sidebar sort/display timestamp; `updated` before the runner has one.
    var effectiveSortAt: Double {
        if let sortAt, sortAt > 0 { return sortAt }
        return updated
    }

    var serverUnread: Bool { (unreadAt ?? 0) > (readAt ?? 0) }

    var folderName: String? {
        guard let cwd, !cwd.isEmpty else { return nil }
        return (cwd as NSString).lastPathComponent
    }
}

struct ToolArtifact: Codable, Hashable, Sendable {
    var name: String?
    var relPath: String?
    var kind: String?
    var summary: String?
    var userFacing: Bool?
    var requestFeedback: Bool?
    var url: String?
}

struct ToolInfo: Codable, Hashable, Sendable {
    var name: String?
    var status: String?
    var verb: String?
    var icon: String?
    var summary: String?
    /// The step as a phrase while it runs and once it is done, written by the runner.
    var doing: String?
    var done: String?
    /// The row's action while running and once done ("Reading chat", "Read chat") and its key detail
    /// ("家庭群, last 40 messages"), written by the runner (runner/tools.py).
    var act: [String]?
    var detail: String?
    var command: String?
    var cwd: String?
    var output: String?
    var exit: Int?
    var args: String?
    var post: String?
    /// The posts a read_board step returned, as the runner split them.
    var posts: [BoardReadPost]?
    var member: String?
    /// Seconds from start to end, once the step finished.
    var secs: Double?
    /// Present on write_file / edit_file steps carrying ArtifactMetadata.
    var artifact: ToolArtifact?

    var running: Bool { status == "running" }
}

/// One post a read_board step returned.
struct BoardReadPost: Codable, Hashable, Sendable {
    var seq: Int?
    var agent: String?
    var text: String?
    var done: Bool?
}

/// An image or media attachment on a transcript item.
struct MediaItem: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var mime: String
    var url: String
    var thumbUrl: String?
    /// The picture's size as shown and a hash of its bytes (`ChatMediaCache` keeps it on disk under it),
    /// from the runner; the transcript sizes the picture's box from them before it loads.
    var w: Int? = nil
    var h: Int? = nil
    var key: String? = nil

    var isImage: Bool { mime.hasPrefix("image/") }
}

/// One entry of a transcript: a message, a thought, a tool step, a note.
struct Item: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var ord: Double
    var kind: String
    var text: String?
    var ts: Double?
    var live: Bool?
    var queued: Bool?
    var sender: String?
    /// On an inbox item: a subagent's report back to this agent (drawn as its hollow clone).
    var subagent: Bool?
    /// On an inbox item: the post's number and channel (channel nil for the agent's own) and its title.
    var seq: Int?
    var channel: String?
    var title: String?
    /// What started a turn that the user did not: on an inbox item "wake" (a post the agent wrote for later to itself);
    /// on a "wake" item "timer" or "task" (its own schedule fired, a background job of its own reported).
    var source: String?
    /// On an inbox item: the brief a new agent was started with, shown as the bubble its conversation starts with.
    var brief: Bool?
    var attachments: [String]?
    var media: [MediaItem]?
    var tool: ToolInfo?
    /// Set by the app on a message the runner has not confirmed: "sending" or "failed".
    var local: String?
    /// On your message: agy's time to first token, in seconds, for the first model call after it.
    var ttft: Double?
    /// On your message, from agy's times: the runner taking it until agy recorded it, and from then until
    /// agy made the model call.
    var pendingSecs: Double?
    var prepSecs: Double?

    var body: String { text ?? "" }
    var isStep: Bool { kind == "tool" || kind == "thought" }
}

struct QuestionOption: Codable, Hashable, Sendable {
    var id: String?
    var name: String?
    var recommended: Bool?
}

/// One question of a form the agent is waiting on (agy's ask_question can ask several at once).
struct QuestionItem: Codable, Hashable, Sendable {
    var key: String
    var title: String
    var multi: Bool?
    var options: [QuestionOption]
    /// The field for a free-form answer, when the question takes one.
    var other: String?
}

struct Question: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var options: [QuestionOption]
    var questions: [QuestionItem]?
}

struct ModelInfo: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String?
    var label: String { name ?? prettyModel(id) }
}

struct PostControl: Codable, Hashable, Sendable {
    var op: String?
    var channel: String?
    var topic: String?
    var members: [String]?
}

struct Post: Codable, Identifiable, Hashable, Sendable {
    var seq: Int
    var agent: String
    /// One line on what the post is, from the board's `post` (older posts and Antigravity's have none).
    var title: String?
    var text: String
    var time: String?
    var kind: String?
    var channel: String?
    var control: PostControl?

    var id: Int { seq }}

struct Member: Codable, Identifiable, Hashable, Sendable {
    var name: String
    /// "worker" (a board member) or "subagent" (started inside its parent's tool call, listed only while
    /// that call runs).
    var kind: String? = nil
    /// A subagent's parent: "coordinator" or a worker's name.
    var parent: String? = nil
    var parentConversation: String? = nil
    /// A subagent's step count and when its call started.
    var steps: Int? = nil
    var since: Double? = nil
    var role: String?
    var conversation: String?
    var state: String
    /// What the avatar shows while it is live: speaking, working, watching, parked or idle.
    var pose: String?
    /// A name he gave it in the app; `name` stays the swarm's own id, which the board and agents use.
    var title: String?
    /// The name the board gave it, when it differs from the id.
    var displayName: String?
    /// One line on what it is doing, from the board (spawn's or update's `brief_title`).
    var briefTitle: String?
    var model: String?
    var lastPost: Post?
    var activity: String?
    var updated: Double?
    /// The bloub mark picked by hand (shape, face, color); nil means the app picks (`Looks`).
    var shape: String?
    var face: String?
    var color: String?
    /// The color the runner gave this member when it first appeared, kept for good.
    var autoColor: String?
    /// A live member's newest thoughts and tool calls (no board talk), for the swarm map's card.
    var recent: [MemberStep]?

    var id: String { conversation ?? name }
    var isSubagent: Bool { kind == "subagent" }
    /// What the app shows for this member.
    /// What the app calls this member everywhere (the user: never its id when anything better exists):
    /// his rename, then the board's name, then its one-line brief title for agents spawned without a
    /// name, and only then the id. Every native view and page shows this, through `label` here, the
    /// serialized `label` on pages, and `AppModel.agentLabel` for an id alone.
    var label: String { [title, displayName, brief].compactMap { $0 }.first { !$0.isEmpty } ?? name }
    var brief: String? { briefTitle.flatMap { $0.isEmpty ? nil : $0 } }
    /// The line under the name: the brief title, unless it already is the name.
    var subtitle: String? { brief == label ? nil : brief }
}

struct MemberStep: Codable, Hashable, Sendable {
    var kind: String
    var text: String
    var icon: String?
    var ts: Double?
    var running: Bool?
}

/// What an agent reports of its own work with the board's `progress` tool: groups of steps.
struct WorkProgress: Codable, Hashable, Sendable {
    struct Count: Codable, Hashable, Sendable {
        var current: Double
        var total: Double
        var unit: String?
    }

    struct Step: Codable, Identifiable, Hashable, Sendable {
        var id: String
        var title: String
        var status: String
        var indent: Int?
        var involved: [String]?
        var count: Count?
        var progress: Double?
        /// Unix seconds.
        var eta: Double?
        var path: String?
        var updated: Double?

        var isActive: Bool { status == "working" || status == "pending" }
        /// 0...1 from the count or the plain progress; nil when the step has neither.
        var fraction: Double? {
            if let count, count.total > 0 { return min(1, max(0, count.current / count.total)) }
            return progress.map { min(1, max(0, $0)) }
        }
        var indicatorText: String? {
            if let count {
                let n: (Double) -> String = { $0 == $0.rounded() ? String(Int($0)) : String($0) }
                return ["\(n(count.current))/\(n(count.total))", count.unit ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
            }
            if let progress { return "\(Int((min(1, max(0, progress)) * 100).rounded()))%" }
            return nil
        }
        var etaText: String? {
            guard isActive, let eta, eta > 0 else { return nil }
            let date = Date(timeIntervalSince1970: eta)
            let f = DateFormatter()
            f.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "M/d HH:mm"
            return f.string(from: date)
        }
    }

    struct Group: Codable, Hashable, Sendable {
        var title: String?
        var steps: [Step]

        /// Done and total of the top-level steps that were not cancelled.
        var tally: (done: Int, total: Int) {
            let top = steps.filter { ($0.indent ?? 0) == 0 && $0.status != "cancelled" }
            return (top.filter { $0.status == "completed" }.count, top.count)
        }
    }

    var updated: Double?
    var groups: [Group]

    var isEmpty: Bool { groups.allSatisfy { $0.steps.isEmpty } }

    /// The same shape as JSON values, for the web transcript.
    var json: Any {
        (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(self))) ?? NSNull()
    }
}

struct SwarmChannel: Codable, Identifiable, Hashable, Sendable {
    var name: String
    var topic: String?
    var archived: Bool?
    var createdBy: String?

    var id: String { name }
}

struct SwarmFrame: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var seq: Int?
    var agent: String?
    var caption: String?
    var time: String?
    var url: String
    var thumbUrl: String?
}

struct SwarmAttention: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var kind: String
    var severity: String?
    var title: String
    var detail: String?
    var agent: String?
    var seq: Int?
}

struct SwarmDetail: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var title: String?
    var members: [Member]
    var board: [Post]
    var progress: WorkProgress? = nil
    var channels: [SwarmChannel]? = nil
    var frames: [SwarmFrame]? = nil
    var attention: [SwarmAttention]? = nil
}

struct ArtifactSummary: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var relPath: String
    var kind: String
    var summary: String?
    var updatedAt: String?
    var mtime: Double?
    var size: Int?
    var userFacing: Bool?
    var requestFeedback: Bool?
    var approved: Bool?
    var approvedAt: Double?
    var url: String?

    private enum CodingKeys: String, CodingKey {
        case id, name, relPath, kind, summary, updatedAt, mtime, size
        case userFacing, requestFeedback, approved, approvedAt, url
    }

    init(id: String, name: String, relPath: String, kind: String, summary: String? = nil,
         updatedAt: String? = nil, mtime: Double? = nil, size: Int? = nil,
         userFacing: Bool? = nil, requestFeedback: Bool? = nil, approved: Bool? = nil,
         approvedAt: Double? = nil, url: String? = nil) {
        self.id = id
        self.name = name
        self.relPath = relPath
        self.kind = kind
        self.summary = summary
        self.updatedAt = updatedAt
        self.mtime = mtime
        self.size = size
        self.userFacing = userFacing
        self.requestFeedback = requestFeedback
        self.approved = approved
        self.approvedAt = approvedAt
        self.url = url
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        relPath = try c.decodeIfPresent(String.self, forKey: .relPath)
            ?? (try c.decodeIfPresent(String.self, forKey: .id))
            ?? (try c.decode(String.self, forKey: .name))
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? relPath
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? (relPath as NSString).lastPathComponent
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "file"
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        if let s = try? c.decodeIfPresent(String.self, forKey: .updatedAt) {
            updatedAt = s
        } else if let n = try? c.decodeIfPresent(Double.self, forKey: .updatedAt) {
            updatedAt = String(Int(n))
        } else {
            updatedAt = nil
        }
        mtime = try? c.decodeIfPresent(Double.self, forKey: .mtime)
        size = try? c.decodeIfPresent(Int.self, forKey: .size)
        userFacing = try? c.decodeIfPresent(Bool.self, forKey: .userFacing)
        requestFeedback = try? c.decodeIfPresent(Bool.self, forKey: .requestFeedback)
        approved = try? c.decodeIfPresent(Bool.self, forKey: .approved)
        if let n = try? c.decodeIfPresent(Double.self, forKey: .approvedAt) {
            approvedAt = n
        } else {
            approvedAt = nil
        }
        url = try c.decodeIfPresent(String.self, forKey: .url)
    }

    var needsReview: Bool { (requestFeedback ?? false) && !(approved ?? false) }

    var symbolName: String {
        switch kind {
        case "html": "chevron.left.forwardslash.chevron.right"
        case "image": "photo"
        case "markdown": "doc.text"
        default: "doc"
        }
    }

    /// Cache-busted API path for `swarm://api/...` so edits never serve stale bytes.
    var versionedURL: String? {
        guard let url, !url.isEmpty else { return nil }
        if let mtime, mtime > 0 {
            let sep = url.contains("?") ? "&" : "?"
            return "\(url)\(sep)v=\(Int(mtime))"
        }
        return url
    }
}

struct ArtifactListResponse: Decodable, Sendable {
    var boot: String?
    var seq: Int?
    var session: String?
    var artifacts: [ArtifactSummary]
}

struct ArtifactDetailResponse: Decodable, Sendable {
    var artifact: ArtifactSummary
    var content: String?
    var mime: String?
}

struct ArtifactFeedbackResponse: Decodable, Sendable {
    var ok: Bool?
    var mode: String?
    var artifact: ArtifactSummary?
    var item: Item?
}

/// What changes about a conversation besides its transcript.
struct SessionState: Codable, Hashable, Sendable {
    var id: String
    var title: String
    var cwd: String?
    var role: String
    var source: String?
    var swarm: String?
    var working: Bool
    var pose: String? = nil
    var waitingOnYou: Bool
    var pinned: Bool?
    var pinnedAt: Double? = nil
    var pinnedWorkers: [PinnedWorker]? = nil
    var section: String?
    var updated: Double
    var sortAt: Double? = nil
    var unreadAt: Double? = nil
    var readAt: Double? = nil
    var preview: String
    var model: String?
    var members: Int?
    var subagents: Int? = nil
    var shape: String?
    var face: String?
    var color: String?
    var models: [ModelInfo]?
    var question: Question?
    var canSend: Bool?
    /// Set by the hub when it answers from its own copy because the conversation's machine is off.
    var offline: Bool?
    var subagent: Bool? = nil

    var summary: SessionSummary {
        SessionSummary(id: id, title: title, cwd: cwd, role: role, source: source, swarm: swarm, working: working,
                       pose: pose, waitingOnYou: waitingOnYou, pinned: pinned, pinnedAt: pinnedAt, section: section, updated: updated,
                       sortAt: sortAt, unreadAt: unreadAt, readAt: readAt,
                       preview: preview, model: model, members: members, subagents: subagents, shape: shape, face: face, color: color,
                       pinnedWorkers: pinnedWorkers, subagent: subagent)
    }
}

/// A conversation with its transcript, as GET /v1/sessions/<id> returns it.
struct SessionDetail: Sendable, Equatable {
    var state: SessionState
    var items: [Item]
    var artifacts: [ArtifactSummary] = []
    var progress: WorkProgress? = nil
    /// Server-side pagination state (false when talking to an older runner that returns all items).
    var hasOlder: Bool = false
    var oldestId: String?

    mutating func apply(upsert: [Item], remove: [String]) {
        if !remove.isEmpty {
            let gone = Set(remove)
            items.removeAll { gone.contains($0.id) }
        }
        var resort = false
        for item in upsert {
            if let i = items.lastIndex(where: { $0.id == item.id }) {
                items[i] = item
            } else {
                if let last = items.last, last.ord > item.ord { resort = true }
                items.append(item)
            }
        }
        if resort { items.sort { $0.ord < $1.ord } }
        dropEchoes()
    }

    /// A message of yours shows first as the app's copy (`local`) or the runner's (`live`), each with
    /// its own id; once the saved copy is in the transcript, the earlier copy goes, whichever event
    /// brought what. A missed remove used to leave both on screen (the user, 2026-12-02: a sent photo
    /// showed twice). Each saved message stands in for at most one earlier copy with the same text and
    /// number of images, sent no more than a minute before it.
    mutating func dropEchoes() {
        func key(_ it: Item) -> String {
            "\((it.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines))#\(it.media?.count ?? it.attachments?.count ?? 0)"
        }
        let early = items.filter { $0.kind == "user" && $0.queued != true && ($0.local != nil || $0.live == true) }
        guard !early.isEmpty else { return }
        var saved = items.filter { $0.kind == "user" && $0.local == nil && $0.live != true && $0.ts != nil }
        guard !saved.isEmpty else { return }
        var gone = Set<String>()
        for it in early {
            let k = key(it), sent = it.ts ?? 0
            if let i = saved.lastIndex(where: { key($0) == k && ($0.ts ?? 0) >= sent - 60 }) {
                gone.insert(it.id)
                saved.remove(at: i)
            }
        }
        if !gone.isEmpty { items.removeAll { gone.contains($0.id) } }
    }

    /// Prepends an older page fetched via `?before=<oldest_id>`, deduplicating by id and keeping chronological order.
    mutating func prepend(_ older: [Item], hasOlder: Bool, oldestId: String?) {
        if !older.isEmpty {
            let existing = Set(items.map(\.id))
            let fresh = older.filter { !existing.contains($0.id) }
            if !fresh.isEmpty {
                items = (fresh + items).sorted { $0.ord < $1.ord }
            }
        }
        self.hasOlder = hasOlder
        self.oldestId = oldestId ?? items.first(where: { $0.local == nil })?.id ?? items.first?.id
    }
}

struct Folder: Codable, Identifiable, Hashable, Sendable {
    var path: String
    var name: String
    var id: String { path }
}

struct Meta: Codable, Sendable {
    var models: [ModelInfo]
    var model: String?
    var folders: [Folder]
    /// Claude Code's models ("opus@high") and default, absent on older runner.
    var claudeModels: [ModelInfo]?
    var claudeModel: String?
    /// The main machine's name, whose folders have plain paths (others' are "<machine>:<path>").
    var machine: String?
    /// Whether "Message While Working" steers by default (false = queue; absent on older runner, defaults true).
    var steering: Bool?
}

struct SessionList: Codable, Sendable {
    var boot: String
    var seq: Int
    var sessions: [SessionSummary]
    /// Archived top-level conversations, newest first (absent on older runner).
    var archived: [SessionSummary]?
    var sections: [String]?
    /// Board id by conversation id, for conversations that are board agents (added by swarmd).
    var agents: [String: String]?
    /// The app's shared settings (Settings > General and Display) as the runner keeps them; only keys someone set.
    /// The runner sends them as `appPrefs`; `prefs` holds only the switches, for apps before build 316.
    var prefs: [String: PrefValue]?

    enum CodingKeys: String, CodingKey { case boot, seq, sessions, archived, sections, agents, prefs, appPrefs }

    /// Only the rows are required: an extra the app cannot read is dropped, so one odd field never takes the list down.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        boot = (try? c.decode(String.self, forKey: .boot)) ?? ""
        seq = (try? c.decode(Int.self, forKey: .seq)) ?? 0
        sessions = try c.decode(Lossy<SessionSummary>.self, forKey: .sessions).items
        archived = (try? c.decodeIfPresent(Lossy<SessionSummary>.self, forKey: .archived))?.items
        sections = try? c.decodeIfPresent([String].self, forKey: .sections)
        agents = try? c.decodeIfPresent([String: String].self, forKey: .agents)
        prefs = (try? c.decodeIfPresent(LossyDict<PrefValue>.self, forKey: .appPrefs))?.items
            ?? (try? c.decodeIfPresent(LossyDict<PrefValue>.self, forKey: .prefs))?.items
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(boot, forKey: .boot)
        try c.encode(seq, forKey: .seq)
        try c.encode(sessions, forKey: .sessions)
        try c.encodeIfPresent(archived, forKey: .archived)
        try c.encodeIfPresent(sections, forKey: .sections)
        try c.encodeIfPresent(agents, forKey: .agents)
        try c.encodeIfPresent(prefs, forKey: .appPrefs)
    }
}

/// An array whose unreadable elements are skipped instead of failing the whole array.
struct Lossy<T: Decodable>: Decodable {
    var items: [T]
    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        var out: [T] = []
        while !c.isAtEnd {
            if let item = try? c.decode(T.self) { out.append(item) }
            else { _ = try? c.decode(Skip.self) }
        }
        items = out
    }
    private struct Skip: Decodable {}
}

/// A dictionary whose unreadable values are skipped instead of failing the whole dictionary.
struct LossyDict<T: Decodable>: Decodable {
    var items: [String: T]
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        var out: [String: T] = [:]
        for key in c.allKeys { if let v = try? c.decode(T.self, forKey: key) { out[key.stringValue] = v } }
        items = out
    }
    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}

/// One shared setting's value: a switch, a number (text size) or a word (appearance).
enum PrefValue: Codable, Equatable, Sendable {
    case bool(Bool), number(Double), string(String)

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else { self = .string(try c.decode(String.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        }
    }

    var any: Any {
        switch self {
        case .bool(let b): b
        case .number(let n): n
        case .string(let s): s
        }
    }
}

struct DetailResponse: Decodable, Sendable {
    var boot: String
    var seq: Int
    var detail: SessionDetail
    var swarm: SwarmDetail?

    private enum Keys: String, CodingKey { case boot, seq, session, hasOlder, oldestId }
    private struct Extra: Decodable {
        var items: [Item]
        var artifacts: [ArtifactSummary]?
        var progress: WorkProgress?
        var swarmDetail: SwarmDetail?
        var hasOlder: Bool?
        var oldestId: String?
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        boot = try c.decode(String.self, forKey: .boot)
        seq = try c.decode(Int.self, forKey: .seq)
        let state = try c.decode(SessionState.self, forKey: .session)
        let extra = try c.decode(Extra.self, forKey: .session)
        let sorted = extra.items.sorted { $0.ord < $1.ord }
        let topHasOlder = try c.decodeIfPresent(Bool.self, forKey: .hasOlder)
        let topOldestId = try c.decodeIfPresent(String.self, forKey: .oldestId)
        detail = SessionDetail(
            state: state,
            items: sorted,
            artifacts: extra.artifacts ?? [],
            progress: extra.progress,
            hasOlder: topHasOlder ?? extra.hasOlder ?? false,
            oldestId: topOldestId ?? extra.oldestId ?? sorted.first?.id
        )
        swarm = extra.swarmDetail
    }
}

/// One message of the /v1/events stream (supports v1 `swarm` and v2 `swarm_members`/`swarm_board`/`swarm_meta`/`artifacts`).
struct ServerEvent: Decodable, Sendable {
    var type: String?
    var seq: Int?
    var boot: String?
    var session: String?
    var upsert: [Item]?
    var remove: [String]?
    var state: SessionState?
    var swarm: SwarmDetail?
    // v=2 incremental swarm & artifact delta fields:
    var id: String?
    var title: String?
    var members: [Member]?
    /// `swarm_members_delta` (v=3): every member's name in order; `members` holds only the changed ones.
    var names: [String]?
    var append: [Post]?
    var artifacts: [ArtifactSummary]?
    var progress: WorkProgress?
    var channels: [SwarmChannel]?
    var frames: [SwarmFrame]?
    var attention: [SwarmAttention]?
}

/// A photo or file waiting in the composer.
struct Attachment: Identifiable, Hashable, Sendable {
    let id = UUID()
    var name: String
    var mime: String
    var data: Data

    var isImage: Bool { mime.hasPrefix("image/") }
}

/// gemini-3.8-flash-low reads as Gemini 3.8 Flash (Low).
func prettyModel(_ id: String) -> String {
    var parts = id.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }
    if let last = parts.last, ["Low", "Medium", "High", "Xhigh", "Minimal"].contains(last), parts.count > 1 {
        parts.removeLast()
        return parts.joined(separator: " ") + " (\(last == "Xhigh" ? "XHigh" : last))"
    }
    return parts.joined(separator: " ")
}

/// agy lists one model per effort ("Gemini 4 Neon (High)"); the app shows a model and its effort as two choices.
struct ModelFamily: Hashable {
    struct Variant: Hashable {
        var effort: String?
        var value: String
    }

    static let efforts = ["minimal", "low", "medium", "high", "xhigh"]
    static func effortLabel(_ key: String?) -> String {
        switch key {
        case "xhigh": "Extra"
        case let k?: k.prefix(1).uppercased() + k.dropFirst()
        case nil: ""
        }
    }

    var name: String
    var variants: [Variant]

    /// Families in the given order, variants low to high. `label` is agy's display name for the id.
    static func group(_ models: [(value: String, label: String)]) -> [ModelFamily] {
        var out: [ModelFamily] = []
        for m in models {
            var name = m.label
            var effort: String?
            if let r = m.label.range(of: #"\s*\((Minimal|Low|Medium|High|XHigh)\)$"#, options: [.regularExpression, .caseInsensitive]) {
                effort = m.label[r].trimmingCharacters(in: CharacterSet(charactersIn: " ()")).lowercased()
                name = String(m.label[..<r.lowerBound])
            }
            if let i = out.firstIndex(where: { $0.name == name }) {
                out[i].variants.append(Variant(effort: effort, value: m.value))
            } else {
                out.append(ModelFamily(name: name, variants: [Variant(effort: effort, value: m.value)]))
            }
        }
        for i in out.indices {
            out[i].variants.sort { (efforts.firstIndex(of: $0.effort ?? "") ?? -1) < (efforts.firstIndex(of: $1.effort ?? "") ?? -1) }
        }
        return out
    }

    /// The variant closest to an effort (ties go to the higher effort).
    func closest(to effort: String?) -> Variant {
        guard let want = efforts(effort) else { return variants.last! }
        return variants.min { a, b in
            let da = abs((Self.efforts.firstIndex(of: a.effort ?? "") ?? want) - want)
            let db = abs((Self.efforts.firstIndex(of: b.effort ?? "") ?? want) - want)
            return da != db ? da < db : (Self.efforts.firstIndex(of: a.effort ?? "") ?? 0) > (Self.efforts.firstIndex(of: b.effort ?? "") ?? 0)
        }!
    }

    private func efforts(_ effort: String?) -> Int? { effort.flatMap { Self.efforts.firstIndex(of: $0) } }
}

/// now, 5m, 3h, 2d: how long ago, as short as the list needs.
func ago(_ ts: Double) -> String {
    guard ts > 0 else { return "" }
    let s = Date().timeIntervalSince1970 - ts
    if s < 60 { return "now" }
    if s < 3600 { return "\(Int(s / 60))m" }
    if s < 86400 { return "\(Int(s / 3600))h" }
    return "\(Int(s / 86400))d"
}

/// A line of markdown as plain text, for previews.
func plain(_ text: String) -> String {
    var s = text.replacingOccurrences(of: "\n", with: " ")
    for mark in ["**", "`", "__"] { s = s.replacingOccurrences(of: mark, with: "") }
    s = s.replacingOccurrences(of: #"\[([^\]]*)\]\([^)]*\)?"#, with: "$1", options: .regularExpression)
    s = s.replacingOccurrences(of: #"(^|\s)(#{1,6}|[-*])\s"#, with: "$1", options: .regularExpression)
    s = s.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
    return s.trimmingCharacters(in: .whitespaces)
}

/// "07:49"
func clock(_ ts: Double) -> String {
    let c = Calendar.current.dateComponents([.hour, .minute], from: Date(timeIntervalSince1970: ts))
    return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
}

/// Remaining quota for one group of models, as agy's /usage panel reports it.
/// One plan limit: how much is left and when it refills. `key` marks the ones that actually run out.
struct UsageLimit: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var remaining: Double
    var reset: Double?
    var key: Bool
}

/// One account's limits (Claude Code, Antigravity), key limits first.
struct UsageAccount: Codable, Identifiable, Hashable, Sendable {
    var name: String
    var plan: String?
    var limits: [UsageLimit]
    var note: String?
    var error: String?
    var id: String { name }
}

struct Usage: Codable, Sendable {
    var accounts: [UsageAccount]
}

/// One key of agy's settings.json the app can change: a switch, or a choice when `options` is set.
struct AgySetting: Codable, Identifiable, Hashable, Sendable {
    struct Option: Codable, Hashable, Sendable {
        var value: String
        var label: String
    }

    var key: String
    var label: String
    var options: [Option]?
    var on: Bool
    var choice: String
    var id: String { key }

    enum CodingKeys: String, CodingKey { case key, label, options, value }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        label = try c.decode(String.self, forKey: .label)
        options = try c.decodeIfPresent([Option].self, forKey: .options)
        on = (try? c.decode(Bool.self, forKey: .value)) ?? false
        choice = (try? c.decode(String.self, forKey: .value)) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(key, forKey: .key)
        try c.encode(label, forKey: .label)
        try c.encodeIfPresent(options, forKey: .options)
        if options == nil { try c.encode(on, forKey: .value) } else { try c.encode(choice, forKey: .value) }
    }
}

struct AgyConfig: Codable, Sendable {
    var version: String
    var trusted: [String]
    var settings: [AgySetting]
}

/// "3h 14m", "6d 6h": how long until a moment.
func until(_ ts: Double) -> String {
    let s = Int(ts - Date().timeIntervalSince1970)
    if s <= 0 { return "now" }
    if s < 3600 { return "\(max(1, s / 60))m" }
    if s < 86400 { return "\(s / 3600)h \((s % 3600) / 60)m" }
    return "\(s / 86400)d \((s % 86400) / 3600)h"
}

/// One turn's latency and model calls, from agy's records (the Reasoning sheet's stats).
struct TurnStats: Codable, Sendable {
    struct Phases: Codable, Sendable {
        var pending: Double?
        var preparing: Double?
        var firstToken: Double?
        var working: Double?
    }

    struct Call: Codable, Sendable, Identifiable {
        var step: Int
        var model: String?
        var ttft: Double?
        var streaming: Double?
        var input: Int
        var cached: Int
        var output: Int
        var thinking: Int
        var prefill: Int?
        var decode: Int?
        var id: Int { step }
    }

    var step: Int
    var phases: Phases
    var calls: [Call]
}

/// What a conversation holds and has cost, for the info sheet.
struct SessionInfo: Codable, Sendable {
    struct Tokens: Codable, Sendable {
        var input: Int
        var cached: Int
        var output: Int
        var thinking: Int
    }

    struct Group: Codable, Hashable, Sendable {
        var key: String?
        var name: String
        var tokens: Int
    }

    struct Context: Codable, Sendable {
        var used: Int
        var max: Int
        var groups: [Group]
    }

    /// Where the agent's working time went (the time between your messages left out).
    struct Time: Codable, Sendable {
        struct Group: Codable, Hashable, Sendable {
            var key: String
            var name: String
            var seconds: Double
        }

        var total: Double
        var runs: Int
        var groups: [Group]
    }

    var id: String
    var cwd: String?
    var source: String?
    var model: String?
    var modelName: String?
    var created: Double?
    var updated: Double?
    var messages: Int
    var steps: Int
    var calls: Int?
    var tokens: Tokens?
    var context: Context?
    var time: Time?
}

/// "8.2K", "160K", "5.4M", "85M": a token count in at most three digits.
func compact(_ n: Int) -> String {
    func short(_ v: Double, _ unit: String) -> String {
        v < 9.95 ? String(format: "%.1f%@", v, unit) : String(format: "%.0f%@", v, unit)
    }
    if n < 1000 { return "\(n)" }
    if n < 999_500 { return short(Double(n) / 1000, "K") }
    return short(Double(n) / 1_000_000, "M")
}

/// "Nov 21, 09:20"
func stamp(_ ts: Double) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "MMM d, HH:mm"
    return f.string(from: Date(timeIntervalSince1970: ts))
}


extension Lossy: Sendable where T: Sendable {}
