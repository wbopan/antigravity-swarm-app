import Foundation

/// An agent on the board, as swarmd's `GET /api/agents` lists it (only what the `@` menu needs).
/// `API` decodes snake_case keys into camelCase.
struct BoardAgent: Decodable, Sendable {
    var name: String
    var label: String
    var briefTitle: String
    var session: String?
    /// The agent that started it: its group's lead. Nil for a lead.
    var parent: String?
    var archived: Bool

    enum CodingKeys: String, CodingKey { case name, displayName, briefTitle, sessionId, parent, archived }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        let display = (try? c.decodeIfPresent(String.self, forKey: .displayName)) ?? nil
        label = display.flatMap { $0.isEmpty ? nil : $0 } ?? name
        briefTitle = ((try? c.decodeIfPresent(String.self, forKey: .briefTitle)) ?? nil) ?? ""
        session = ((try? c.decodeIfPresent(String.self, forKey: .sessionId)) ?? nil).flatMap { $0.isEmpty ? nil : $0 }
        parent = ((try? c.decodeIfPresent(String.self, forKey: .parent)) ?? nil).flatMap { $0.isEmpty ? nil : $0 }
        if let n = try? c.decodeIfPresent(Int.self, forKey: .archived) { archived = n != 0 }
        else { archived = ((try? c.decodeIfPresent(Bool.self, forKey: .archived)) ?? nil) ?? false }
    }
}

/// A board agent's display name and conversation, for `AppModel.agentRef`.
struct BoardLabel: Equatable, Sendable {
    var label: String
    var session: String?
}

/// An agent named in text, resolved (`AppModel.agentRef`): its board id, display name, conversation
/// and mark. `known` is false for an id the app cannot find (deleted): gray mark, the id as its name.
struct AgentRef: Equatable {
    var id: String
    var name: String
    var conversation: String?
    var look: Look
    var known: Bool

    /// A name that never wraps inside: word joiners between its characters (CJK breaks anywhere)
    /// and no-break spaces for its spaces.
    static func unbroken(_ name: String) -> String {
        name.replacingOccurrences(of: " ", with: "\u{00A0}").map(String.init).joined(separator: "\u{2060}")
    }
}

/// The composer's `@` menu: every agent on the board, ranked by `PaletteRank` (its own group first,
/// then pinned, then the rest, with recent use). Served to the page at `/v1/complete/agents`.
@MainActor
enum Mentions {
    private static var agents: [BoardAgent] = []
    private static var loadedAt = Date.distantPast

    private static func load(_ model: AppModel) async {
        guard Date().timeIntervalSince(loadedAt) > 30,
              let list = try? await model.api.get("/api/agents", as: Lossy<BoardAgent>.self) else { return }
        agents = list.items
        loadedAt = Date()
        model.setBoardLabels(Dictionary(agents.map { ($0.name, BoardLabel(label: $0.label, session: $0.session)) },
                                        uniquingKeysWith: { a, _ in a }))
        // A worker's mark is its place in its lead's swarm: load the swarms not loaded yet, so the
        // menu and the page's chips draw the mark the chat list draws (`AppModel.look(of:)`).
        let sessions = Dictionary(agents.compactMap { a in a.session.map { (a.name, $0) } }, uniquingKeysWith: { a, _ in a })
        let leads = Set(agents.compactMap { a -> String? in
            guard let s = a.session, a.parent != nil, model.member(for: s) == nil else { return nil }
            var top = a
            for _ in 0..<8 { guard let p = top.parent, let up = agents.first(where: { $0.name == p }) else { break }; top = up }
            return sessions[top.name]
        })
        await withTaskGroup(of: Void.self) { group in
            for lead in leads where model.swarms.peek(lead) == nil { group.addTask { await model.ensureSwarm(lead) } }
        }
    }

    /// The board list again (at most every 30 s), so `AppModel.agentRef` knows agents spawned since.
    static func refresh(_ model: AppModel) async { await load(model) }

    /// What a composer's web view asks (`ChatWebHost.mentionProvider`).
    static func provider(_ model: AppModel) -> (String?, String?) async -> Data {
        { [model] session, query in
            if let query { return await complete(session: session, query: query, model: model) }
            return await labels(model: model)
        }
    }

    /// Every agent's name by its id, where they differ (a sent "@id" reads as "@name" in the
    /// transcript), and every agent's mark by its id and by its conversation, so a chip for an agent
    /// outside the page's own swarm draws the mark the chat list draws.
    static func labels(model: AppModel) async -> Data {
        await load(model)
        var labels: [String: String] = [:]
        var looks: [String: [String: String]] = [:]
        for a in agents {
            if a.label != a.name { labels[a.name] = a.label }
            let look = look(a, model: model)
            var row = ["shape": look.shape, "face": look.face, "color": look.hex, "name": a.name, "label": a.label]
            if let s = a.session { row["conversation"] = s; looks[s] = row }
            looks[a.name] = row
        }
        // A worker whose lead's swarm is still loading has no mark of its own yet (it would get its
        // summary's round one): the page asks again shortly (the user 2026-12-01, a red disc for a blue hexagon).
        let pending = agents.contains { a in
            guard let s = a.session, a.parent != nil, !a.archived else { return false }
            return model.member(for: s) == nil && !model.hasSavedLook(s)
        }
        return (try? JSONSerialization.data(withJSONObject: ["labels": labels, "looks": looks, "pending": pending])) ?? Data("{\"labels\":{}}".utf8)
    }

    /// The page's answer for the draft of conversation `session` (nil on Home) and the text after "@".
    static func complete(session: String?, query: String, model: AppModel) async -> Data {
        await load(model)
        let me = session.flatMap { model.boardIDs[$0] }
        let lead = me.flatMap { name in agents.first { $0.name == name } }.map { $0.parent ?? $0.name }
        let pinnedSessions = Set(model.sessions.filter(\.isPinned).map(\.id) + model.pinnedWorkers.values.flatMap { $0.map(\.id) })
        let term = query.trimmingCharacters(in: .whitespaces)
        let candidates = agents.filter { $0.name != me && (!$0.archived || !term.isEmpty) }
        let usage = RecentUse.all()
        let now = Date().timeIntervalSince1970
        let items = candidates.map { a in
            let inGroup = lead != nil && (a.name == lead || a.parent == lead)
            return PaletteRank.Item(
                texts: [a.label, a.name], extra: a.briefTitle.isEmpty ? [] : [a.briefTitle],
                relation: PaletteRank.mentionRelation(inGroup: inGroup, pinned: a.session.map(pinnedSessions.contains) ?? false,
                                                     archived: a.archived),
                uses: PaletteRank.usePoints(usage[useKey(a.name, session: a.session)] ?? [], now: now))
        }
        let rows: [[String: Any]] = PaletteRank.rank(items, query: term, limit: 30, table: PaletteRank.mentionPoints).map { i in
            let a = candidates[i]
            let look = look(a, model: model)
            var row: [String: Any] = ["name": a.name, "label": a.label, "detail": a.briefTitle,
                                      "shape": look.shape, "face": look.face, "color": look.hex]
            if let s = a.session { row["session"] = s }
            return row
        }
        return (try? JSONSerialization.data(withJSONObject: ["items": rows])) ?? Data("{\"items\":[]}".utf8)
    }

    /// Picking an agent in the menu is a use of it, as opening it is.
    static func picked(_ name: String, session: String?) {
        RecentUse.note(useKey(name, session: session))
    }

    private static func useKey(_ name: String, session: String?) -> String { session ?? "agent:" + name }

    /// Its mark: the chat list's (`AppModel.look(of:)`), by its conversation.
    private static func look(_ a: BoardAgent, model: AppModel) -> Look {
        model.look(of: a.session ?? a.name)
    }
}
