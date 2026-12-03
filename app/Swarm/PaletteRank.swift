import Foundation

/// The command center's order (the user, 2026-12-01: "when I type something here, what do I most likely
/// want first?"). All of its rules live in this file.
///
/// A row's score is how well the text matches (`matchPoints`) plus where the user is (`points`, by the
/// row's `relation`) plus how much he used it lately (`usePoints`). The match steps are wide, so a
/// much better match (the whole name, the start of the name) wins over any place; between close
/// matches the place decides. Use lifts a row by one step of the place table at most.
/// Equal scores go by the loose match score, then by the order the rows came in, so equal rows never
/// trade places between keystrokes. With nothing typed only place and use count.
enum PaletteRank {
    /// What a row is to the place the command center was opened from.
    enum Relation {
        /// A command on the agent at the left of the field (rename, pin, archive, stop, its board),
        /// or a page command while a web page or remote desktop is on screen.
        case action
        /// An agent pinned in the chat list.
        case pinned
        /// An agent of the target's group: its lead, its siblings, its workers.
        case group
        /// Any other command.
        case command
        /// An agent of another group.
        case other
        /// The target itself.
        case target
        /// An archived agent.
        case archived
    }

    /// The place table. Steps of 10; `usePoints` gives at most 15.
    static func points(_ relation: Relation) -> Int {
        switch relation {
        case .action: 40
        case .pinned: 30
        case .group: 20
        case .command, .other: 10
        case .target: 0
        case .archived: -20
        }
    }

    /// The composer's `@` menu (the user, 2026-12-01): the agent's own group first, then the pinned
    /// ones, then the rest. Same steps as `points`.
    static func mentionPoints(_ relation: Relation) -> Int {
        switch relation {
        case .group: 40
        case .pinned: 30
        case .archived: -20
        default: 10
        }
    }

    static func mentionRelation(inGroup: Bool, pinned: Bool, archived: Bool) -> Relation {
        if archived { return .archived }
        if inGroup { return .group }
        if pinned { return .pinned }
        return .other
    }

    /// The match table: the whole name, its start, the start of a later word, anything looser.
    static func matchPoints(_ tight: Fuzzy.Tight?) -> Int {
        switch tight {
        case .exact?: 60
        case .prefix?: 40
        case .word?: 20
        case nil: 0
        }
    }

    /// Commands that act on the target agent, or on its group.
    static let agentActions: Set<String> = [
        "pin", "rename", "move", "archive", "avatar", "changeModel", "stop", "copyID", "details",
        "coordinator", "goToMember", "nextMember", "previousMember", "messageMember", "overview", "board", "reel", "artifact",
    ]
    /// Commands about the pane's pages.
    static let pageActions: Set<String> = ["newTab", "desktop", "closeTab"]

    /// Where the command center was opened.
    struct Place {
        /// The agent commands act on; nil on Home.
        var target: String?
        /// Agents pinned in the chat list (chats and pinned workers).
        var pinned: Set<String> = []
        /// The target's group: its lead and every member.
        var group: Set<String> = []
        /// A web page or remote desktop is on screen in the pane.
        var pageOnScreen = false
    }

    static func relation(command id: String, at place: Place) -> Relation {
        if place.target != nil, agentActions.contains(id) { return .action }
        if place.pageOnScreen, pageActions.contains(id) { return .action }
        return .command
    }

    static func relation(agent id: String, archived: Bool, at place: Place) -> Relation {
        if archived { return .archived }
        if id == place.target { return .target }
        if place.pinned.contains(id) { return .pinned }
        if place.group.contains(id) { return .group }
        return .other
    }

    /// Recent use: 4 for each use in the last day, 2 in the last week, 1 in the last 30 days, at most 15.
    static func usePoints(_ times: [Double], now: Double) -> Int {
        let sum = times.reduce(0) { total, t in
            let age = now - t
            return total + (age < 86_400 ? 4 : age < 7 * 86_400 ? 2 : age < 30 * 86_400 ? 1 : 0)
        }
        return min(sum, 15)
    }

    struct Item {
        /// The texts the query is matched against: the title and its aliases.
        var texts: [String]
        /// Texts that count only when the query starts a word of them (an agent's brief title: a
        /// loose match in a long line means nothing).
        var extra: [String] = []
        var relation: Relation
        var uses = 0
    }

    /// The indices of the items to show, best first: those that match `query`, or all of them when
    /// it is empty.
    static func rank(_ items: [Item], query: String, limit: Int = 60,
                     table: (Relation) -> Int = points) -> [Int] {
        let term = query.trimmingCharacters(in: .whitespaces)
        var scored: [(index: Int, total: Int, score: Int)] = []
        for (i, item) in items.enumerated() {
            let place = table(item.relation) + item.uses
            if term.isEmpty {
                scored.append((i, place, 0))
            } else if let score = Fuzzy.score(term, item.texts) {
                let tight = [Fuzzy.tight(term, item.texts), Fuzzy.tight(term, item.extra)].compactMap { $0 }.max()
                scored.append((i, matchPoints(tight) + place, score))
            } else if let tight = Fuzzy.tight(term, item.extra) {
                scored.append((i, matchPoints(tight) + place, 0))
            }
        }
        scored.sort { a, b in
            if a.total != b.total { return a.total > b.total }
            if a.score != b.score { return a.score > b.score }
            return a.index < b.index
        }
        return scored.prefix(limit).map(\.index)
    }
}
