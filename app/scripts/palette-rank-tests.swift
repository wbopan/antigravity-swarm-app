// Unit tests for PaletteRank, the command center's order. Run by scripts/agent-state-check.js, which
// compiles this with Swarm/PaletteRank.swift and Swarm/Fuzzy.swift.
import Foundation

var failures = 0
func check(_ cond: Bool, _ what: String, line: Int = #line) {
    if !cond { failures += 1; print("FAIL line \(line): \(what)") }
}

let now = 1_800_000_000.0
let day = 86_400.0

typealias R = PaletteRank
func cmd(_ title: String, _ zh: [String] = [], _ rel: R.Relation = .command, uses: Int = 0) -> R.Item {
    R.Item(texts: [title] + zh, relation: rel, uses: uses)
}
func agent(_ name: String, _ rel: R.Relation, uses: Int = 0) -> R.Item {
    R.Item(texts: [name], relation: rel, uses: uses)
}
/// Titles in ranked order.
func order(_ items: [R.Item], _ query: String) -> [String] {
    R.rank(items, query: query).map { items[$0].texts[0] }
}
func before(_ items: [R.Item], _ query: String, _ a: String, _ b: String) -> Bool {
    let o = order(items, query)
    guard let ia = o.firstIndex(of: a), let ib = o.firstIndex(of: b) else { return false }
    return ia < ib
}

// Relations: what a row is to the place.
let onX = R.Place(target: "x", pinned: ["p", "x"], group: ["x", "lead", "sib"])
check(R.relation(command: "archive", at: onX) == .action, "archive acts on the agent")
check(R.relation(command: "board", at: onX) == .action, "the board is an action on its group")
check(R.relation(command: "settings", at: onX) == .command, "settings is a plain command")
check(R.relation(command: "newTab", at: onX) == .command, "page commands are plain without a page")
var onPage = onX
onPage.pageOnScreen = true
check(R.relation(command: "closeTab", at: onPage) == .action, "page commands rise while a page is on screen")
check(R.relation(command: "archive", at: R.Place()) == .command, "no target on Home: no actions")
check(R.relation(agent: "x", archived: false, at: onX) == .target, "the target itself, even when pinned")
check(R.relation(agent: "p", archived: false, at: onX) == .pinned, "pinned agent")
check(R.relation(agent: "sib", archived: false, at: onX) == .group, "sibling is in the group")
check(R.relation(agent: "lead", archived: false, at: onX) == .group, "the lead is in the group")
check(R.relation(agent: "q", archived: false, at: onX) == .other, "agent of another group")
check(R.relation(agent: "p", archived: true, at: onX) == .archived, "archived")

// On agent X, typing "ar": Archive X comes before the agent Arxiv-bot.
let onAgent = [agent("Arxiv-bot", .other), cmd("Archive", ["归档"], .action), cmd("Change Avatar", [], .action)]
check(order(onAgent, "ar").first == "Archive", "ar: Archive first, got \(order(onAgent, "ar"))")
// Even when Arxiv-bot is pinned and opened a little: the action outranks it.
let onAgent2 = [agent("Arxiv-bot", .pinned, uses: 4), cmd("Archive", [], .action)]
check(order(onAgent2, "ar").first == "Archive", "ar: Archive beats a pinned, used agent")

// Pinned beats group beats other at equal match.
let agents = [agent("worker-c", .other), agent("worker-b", .group), agent("worker-a", .pinned)]
check(order(agents, "work") == ["worker-a", "worker-b", "worker-c"], "pinned > group > other, got \(order(agents, "work"))")
check(order(agents, "") == ["worker-a", "worker-b", "worker-c"], "same order with nothing typed")

// Frequent beats rare at equal match and relation.
let used = [agent("deploy-rare", .other), agent("deploy-often", .other, uses: R.usePoints([now - 60, now - 3600], now: now))]
check(order(used, "dep").first == "deploy-often", "frequent first, got \(order(used, "dep"))")
// Use lifts one step, not two.
let lift = [agent("api-group", .group), agent("api-other", .other, uses: 15)]
check(order(lift, "api").first == "api-other", "much use lifts an other agent over an unused group one")
let noTwo = [agent("api-pinned", .pinned), agent("api-other", .other, uses: 15)]
check(order(noTwo, "api").first == "api-pinned", "use never lifts two steps")

// Match points: exact name beats a word-start action; a name prefix beats a loose action.
let exact = [cmd("Show Board", [], .action), agent("bo", .other)]
check(order(exact, "bo").first == "bo", "exact name first, got \(order(exact, "bo"))")
let word = [cmd("Rename", [], .action), agent("rn-bot", .other)]
check(order(word, "rn").first == "rn-bot", "word start beats a loose action match, got \(order(word, "rn"))")
let multi = [cmd("Show Progress Reel", [], .action), agent("Show board", .other)]
check(order(multi, "show bo").first == "Show board", "every word starts a word")

// Pinyin: initials and full syllables count as word starts.
check(Fuzzy.tight("gd", "归档") == .exact, "initials spell the whole name")
check(Fuzzy.tight("guidang", "归档") == .exact, "full pinyin spells the whole name")
check(Fuzzy.tight("dang", "归档") == .word, "a later character starts a word")
check(Fuzzy.tight("arc", "Archive") == .prefix, "prefix")
check(Fuzzy.tight("are", "You are v2-lead") == .word, "a later word")
check(Fuzzy.tight("show bo", "Show Board") == .prefix, "words from the start")
check(Fuzzy.tight("bo show", "Show Board") == .word, "words out of order")
check(Fuzzy.tight("archive", "Archive") == .exact, "whole word, any case")
check(Fuzzy.tight("rch", "Archive") == nil, "inside a word is loose")
check(Fuzzy.tight("bot", "Arxiv-bot") == .word, "after a hyphen")
check(Fuzzy.tight("showboard", "Show Board") == .exact, "spaces skipped for exact")
let zh = [agent("Arxiv-gd", .other), cmd("Archive", ["归档"], .action)]
check(order(zh, "gd").first == "Archive", "归档 by its initials, exact")

// Archived agents sink: a used live agent's loose match beats an archived prefix; exact still finds them.
let home = [agent("ARR Rebuttal", .archived), agent("You are v2-lead", .archived), agent("Agentix Performance", .other, uses: 15)]
check(order(home, "ar").first == "Agentix Performance", "used live agent before archived prefix, got \(order(home, "ar"))")
let homeExact = [agent("ARR Rebuttal", .archived), agent("Agentix Performance", .other)]
check(order(homeExact, "arr rebuttal").first == "ARR Rebuttal", "exact finds archived")
check(before(home, "ar", "ARR Rebuttal", "You are v2-lead"), "prefix before a later word")
// A pinned agent used a lot can pass an action (one step), one used a little cannot.
let heavy = [cmd("Archive", [], .action), agent("Arxiv-bot", .pinned, uses: 15)]
check(order(heavy, "ar").first == "Arxiv-bot", "use lifts one step")

// Equal rows keep their given order, whatever is typed.
let ties = [agent("alpha one", .other), agent("alpha two", .other), agent("alpha three", .other)]
for q in ["", "a", "al", "alp", "alpha"] {
    check(order(ties, q) == ["alpha one", "alpha two", "alpha three"], "stable on '\(q)': \(order(ties, q))")
}

// Use points.
check(R.usePoints([], now: now) == 0, "unused")
check(R.usePoints([now - 100], now: now) == 4, "today")
check(R.usePoints([now - 3 * day], now: now) == 2, "this week")
check(R.usePoints([now - 20 * day], now: now) == 1, "this month")
check(R.usePoints([now - 40 * day], now: now) == 0, "older")
check(R.usePoints(Array(repeating: now - 100, count: 10), now: now) == 15, "capped")

// The composer's @ menu: own group > pinned > other, by name, id, pinyin; brief titles count only on a word start.
func mention(_ label: String, _ id: String, brief: String = "", inGroup: Bool = false, pinned: Bool = false,
             archived: Bool = false, uses: Int = 0) -> R.Item {
    R.Item(texts: [label, id], extra: brief.isEmpty ? [] : [brief],
           relation: R.mentionRelation(inGroup: inGroup, pinned: pinned, archived: archived), uses: uses)
}
func morder(_ items: [R.Item], _ q: String) -> [String] {
    R.rank(items, query: q, table: R.mentionPoints).map { items[$0].texts[0] }
}
check(R.mentionRelation(inGroup: true, pinned: true, archived: false) == .group, "group wins over pinned for @")
let board = [mention("滑动引用", "swipe-quote", brief: "左滑一行加引用"),
             mention("Infra", "kenil", brief: "管理和开发 infra", pinned: true),
             mention("命令面板排序", "cmdk-rank", inGroup: true)]
check(morder(board, "") == ["命令面板排序", "Infra", "滑动引用"], "empty @: group, pinned, other: \(morder(board, ""))")
check(morder(board, "hd").first == "滑动引用", "@ by pinyin initials across groups: \(morder(board, "hd"))")
check(morder(board, "swipe").first == "滑动引用", "@ by id")
check(morder(board, "kenil").first == "Infra", "@ by id, exact")
check(morder(board, "管理").first == "Infra", "@ by brief title word")
let briefLoose = [mention("Alpha", "alpha", brief: "a long line about reviewing things")]
check(morder(briefLoose, "rvw").isEmpty, "a loose match in a brief title does not count")
let mgroups = [mention("work-c", "c"), mention("work-b", "b", pinned: true), mention("work-a", "a", inGroup: true)]
check(morder(mgroups, "work") == ["work-a", "work-b", "work-c"], "@ order at equal match: \(morder(mgroups, "work"))")

// Non-matching rows drop out.
check(order(onAgent, "zzz").isEmpty, "no match")

if failures > 0 { print("palette rank tests: \(failures) FAILED"); exit(1) }
print("palette rank tests: PASSED")
