import Foundation

/// One conversation as swarmd lists it.
struct SessionSummary: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var cwd: String?
    var role: String
    var source: String?
    var swarm: String?
    var working: Bool
    var waitingOnYou: Bool
    var pinned: Bool?
    var section: String?
    var updated: Double
    var preview: String
    var model: String?
    var members: Int?
    var busy: Int?

    var isWorker: Bool { role == "worker" }
    var isPinned: Bool { pinned ?? false }

    var folderName: String? {
        guard let cwd, !cwd.isEmpty else { return nil }
        return (cwd as NSString).lastPathComponent
    }
}

struct ToolInfo: Codable, Hashable, Sendable {
    var name: String?
    var status: String?
    var verb: String?
    var icon: String?
    var summary: String?
    var command: String?
    var cwd: String?
    var output: String?
    var exit: Int?
    var args: String?
    var post: String?
    var member: String?

    var running: Bool { status == "running" }
}

/// An image or media attachment on a transcript item.
struct MediaItem: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var mime: String
    var url: String
    var thumbUrl: String?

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
    var attachments: [String]?
    var media: [MediaItem]?
    var tool: ToolInfo?
    /// Set by the app on a message swarmd has not confirmed: "sending" or "failed".
    var local: String?

    var body: String { text ?? "" }
    var isStep: Bool { kind == "tool" || kind == "thought" }
}

struct QuestionOption: Codable, Hashable, Sendable {
    var id: String?
    var name: String?
}

struct Question: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var options: [QuestionOption]
}

struct ModelInfo: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String?
    var label: String { name ?? prettyModel(id) }
}

struct Post: Codable, Identifiable, Hashable, Sendable {
    var seq: Int
    var agent: String
    var text: String
    var time: String?
    var kind: String?

    var id: Int { seq }
}

struct Member: Codable, Identifiable, Hashable, Sendable {
    var name: String
    var role: String?
    var conversation: String?
    var state: String
    var model: String?
    var lastPost: Post?
    var activity: String?
    var updated: Double?

    var id: String { conversation ?? name }
}

struct SwarmDetail: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var title: String?
    var members: [Member]
    var board: [Post]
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
    var waitingOnYou: Bool
    var pinned: Bool?
    var section: String?
    var updated: Double
    var preview: String
    var model: String?
    var members: Int?
    var busy: Int?
    var models: [ModelInfo]?
    var question: Question?
    var canSend: Bool?

    var summary: SessionSummary {
        SessionSummary(id: id, title: title, cwd: cwd, role: role, source: source, swarm: swarm, working: working,
                       waitingOnYou: waitingOnYou, pinned: pinned, section: section, updated: updated,
                       preview: preview, model: model, members: members, busy: busy)
    }
}

/// A conversation with its transcript, as GET /v1/sessions/<id> returns it.
struct SessionDetail: Sendable {
    var state: SessionState
    var items: [Item]
    /// Server-side pagination state (false when talking to legacy swarmd that returns all items).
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
        self.oldestId = oldestId ?? items.first?.id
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
}

struct SessionList: Codable, Sendable {
    var boot: String
    var seq: Int
    var sessions: [SessionSummary]
    var sections: [String]?
}

struct DetailResponse: Decodable, Sendable {
    var boot: String
    var seq: Int
    var detail: SessionDetail
    var swarm: SwarmDetail?

    private enum Keys: String, CodingKey { case boot, seq, session, hasOlder, oldestId }
    private struct Extra: Decodable {
        var items: [Item]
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
            hasOlder: topHasOlder ?? extra.hasOlder ?? false,
            oldestId: topOldestId ?? extra.oldestId ?? sorted.first?.id
        )
        swarm = extra.swarmDetail
    }
}

/// One message of the /v1/events stream (supports both v1 `swarm` and v2 `swarm_members`/`swarm_board`).
struct ServerEvent: Decodable, Sendable {
    var type: String?
    var seq: Int?
    var boot: String?
    var session: String?
    var upsert: [Item]?
    var remove: [String]?
    var state: SessionState?
    var swarm: SwarmDetail?
    // v=2 incremental swarm delta fields:
    var id: String?
    var title: String?
    var members: [Member]?
    var append: [Post]?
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
struct UsageGroup: Codable, Identifiable, Hashable, Sendable {
    var name: String
    var models: String
    var buckets: [UsageBucket]
    var id: String { name }
}

struct UsageBucket: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var window: String?
    var remaining: Double
    var reset: Double?

    var title: String {
        switch window {
        case "5h": "5 Hours"
        case "weekly": "Week"
        default: window ?? id
        }
    }
}

struct Usage: Codable, Sendable {
    var groups: [UsageGroup]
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

struct AgyPlugin: Codable, Identifiable, Hashable, Sendable {
    var name: String
    var version: String
    var enabled: Bool
    var skills: Int
    var mcp: Int
    var id: String { name }

    /// "8 skills, 1 MCP server"
    var parts: String {
        var out: [String] = []
        if skills > 0 { out.append(skills == 1 ? "1 skill" : "\(skills) skills") }
        if mcp > 0 { out.append(mcp == 1 ? "1 MCP server" : "\(mcp) MCP servers") }
        return (["v" + version] + out).joined(separator: ", ")
    }
}

struct AgyConfig: Codable, Sendable {
    var version: String
    var trusted: [String]
    var settings: [AgySetting]
    var plugins: [AgyPlugin]?
}

/// "3h 14m", "6d 6h": how long until a moment.
func until(_ ts: Double) -> String {
    let s = Int(ts - Date().timeIntervalSince1970)
    if s <= 0 { return "now" }
    if s < 3600 { return "\(max(1, s / 60))m" }
    if s < 86400 { return "\(s / 3600)h \((s % 3600) / 60)m" }
    return "\(s / 86400)d \((s % 86400) / 3600)h"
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
        var name: String
        var tokens: Int
    }

    struct Context: Codable, Sendable {
        var used: Int
        var max: Int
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
    var firstToken: Double?
    var generating: Double?
}

/// "70.6K", "1.2M": a token count short enough for a row.
func compact(_ n: Int) -> String {
    if n < 1000 { return "\(n)" }
    if n < 1_000_000 { return String(format: n < 100_000 ? "%.1fK" : "%.0fK", Double(n) / 1000) }
    return String(format: "%.2fM", Double(n) / 1_000_000)
}

/// "Nov 21, 09:20"
func stamp(_ ts: Double) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "MMM d, HH:mm"
    return f.string(from: Date(timeIntervalSince1970: ts))
}
