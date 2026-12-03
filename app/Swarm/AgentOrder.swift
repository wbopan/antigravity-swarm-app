import Foundation

/// The order of the Overview's Agents list: newest activity first, with a light lift for agents
/// the user opened often in the last week (the user: "frecency, but mainly recency").
///
/// A row's age (now minus the time it shows) is divided by a lift of 1 + 0.1 per open, at most 1.4
/// (four opens). So an often-opened agent passes one up to 1.4 times newer (13m over 10m, 1d over
/// 18h) and never one much newer (13m stays under 8m). Ages under a minute count as a minute, so
/// rows that are all "now" keep their recency order.
enum AgentOrder {
    static let window: Double = 7 * 86_400
    static let perOpen = 0.1
    static let maxOpens = 4

    /// Ids by rank, best first. `at` is the time each row shows; ties keep the given order.
    static func rank(_ rows: [(id: String, at: Double)], opens: [String: Int], now: Double) -> [String] {
        func score(_ r: (id: String, at: Double)) -> Double {
            let age = max(now - r.at, 60)
            let lift = 1 + perOpen * Double(min(opens[r.id] ?? 0, maxOpens))
            return age / lift
        }
        return rows.enumerated()
            .sorted { a, b in
                let (sa, sb) = (score(a.element), score(b.element))
                return sa != sb ? sa < sb : a.offset < b.offset
            }
            .map(\.element.id)
    }

    /// Opens in the last week, by conversation id (`RecentUse`).
    static func recentOpens(now: Double = Date().timeIntervalSince1970) -> [String: Int] {
        RecentUse.counts(within: window, now: now)
    }
}
