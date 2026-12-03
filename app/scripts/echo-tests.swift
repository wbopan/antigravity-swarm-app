// Unit tests for SessionDetail.dropEchoes: your message never shows twice once its saved copy lands.
// Run by scripts/agent-state-check.js, compiled with Swarm/Models.swift.
import Foundation

var failures = 0
func check(_ cond: Bool, _ what: String, line: Int = #line) {
    if !cond { failures += 1; print("FAIL line \(line): \(what)") }
}
func state() -> SessionState {
    SessionState(id: "c", title: "", cwd: nil, role: "coordinator", source: "cli", swarm: nil, working: true,
                 waitingOnYou: false, pinned: nil, section: nil, updated: 0, preview: "", model: nil, members: nil,
                 shape: nil, face: nil, color: nil, models: nil, question: nil, canSend: true, offline: nil)
}
func user(_ id: String, _ text: String, ts: Double, ord: Double, live: Bool? = nil, local: String? = nil, images: Int = 0) -> Item {
    var it = Item(id: id, ord: ord, kind: "user", text: text, ts: ts, live: live, local: local)
    if images > 0 { it.media = (0..<images).map { MediaItem(id: "\(id)-\($0)", name: "p.jpg", mime: "image/jpeg", url: "u", thumbUrl: "u") } }
    return it
}

// The saved copy arrives while the runner's live copy is still there (its remove was missed).
var d = SessionDetail(state: state(), items: [user("live1", "这是什么建筑群", ts: 100, ord: 2_050_000_001, live: true, images: 1)])
d.apply(upsert: [user("s1", "这是什么建筑群", ts: 101, ord: 1, images: 1)], remove: [])
check(d.items.map(\.id) == ["s1"], "saved copy replaces the live one: \(d.items.map(\.id))")

// The app's own copy, then the saved copy, without the live one ever arriving.
d = SessionDetail(state: state(), items: [user("local1", "hi", ts: 200, ord: 3_000_000_001, local: "sending")])
d.apply(upsert: [user("s2", "hi", ts: 199, ord: 2)], remove: [])
check(d.items.map(\.id) == ["s2"], "saved copy replaces the local one")

// The live copy arriving after the saved one (a late reply to the send) does not come back.
d.apply(upsert: [user("live2", "hi", ts: 199, ord: 2_050_000_002, live: true)], remove: [])
check(d.items.map(\.id) == ["s2"], "late live copy dropped: \(d.items.map(\.id))")

// The same words sent again later are a new message, not an echo of the old one.
d = SessionDetail(state: state(), items: [user("s3", "ok", ts: 100, ord: 3)])
d.apply(upsert: [user("local2", "ok", ts: 500, ord: 3_000_000_002, local: "sending")], remove: [])
check(d.items.count == 2, "a repeat sent minutes later stays")

// Two quick "ok"s, one saved so far: one sending copy stays.
d = SessionDetail(state: state(), items: [user("local3", "ok", ts: 600, ord: 3_000_000_003, local: "sending"),
                                          user("local4", "ok", ts: 601, ord: 3_000_000_004, local: "sending")])
d.apply(upsert: [user("s4", "ok", ts: 600, ord: 4)], remove: [])
check(d.items.filter { $0.local != nil }.count == 1, "one saved copy absorbs one sending copy")

// A photo with no text is not the echo of a text message.
d = SessionDetail(state: state(), items: [user("local5", "", ts: 700, ord: 3_000_000_005, local: "sending", images: 1)])
d.apply(upsert: [user("s5", "", ts: 700, ord: 5)], remove: [])
check(d.items.count == 2, "image count must match")

// A queued repeat of a message sent seconds earlier is NOT dropped as an echo of the saved one.
var qItem = user("local6", "继续", ts: 820, ord: 3_000_000_006, live: true, local: "sending")
qItem.queued = true
d = SessionDetail(state: state(), items: [user("s6", "继续", ts: 800, ord: 6)])
d.apply(upsert: [qItem], remove: [])
check(d.items.count == 2 && d.items.last?.queued == true, "queued repeat must not be dropped as echo")

print(failures == 0 ? "echo tests: ok" : "echo tests: \(failures) failed")
exit(failures == 0 ? 0 : 1)
