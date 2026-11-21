import SwiftUI

/// How a step reads in one line: a verb and what it acted on.
/// Shared by the WebView payload serializer, `StepDetail`, and `InfoView`.
enum StepText {
    /// agy names what a step did in the past tense; while it runs the line reads in the present.
    private static let present: [String: String] = [
        "Ran": "Running", "Analyzed": "Reading", "Edited": "Editing", "Created": "Creating", "Searched": "Searching",
        "Posted": "Posting", "Read": "Reading board", "Waiting": "Waiting", "Spawned": "Starting", "Checked": "Checking",
        "Listed": "Listing", "Messaged": "Messaging", "Started": "Starting",
    ]

    static func verb(_ item: Item, running: Bool = false) -> String {
        if item.kind == "thought" { return "Thought" }
        let t = item.tool
        var v = t?.verb ?? ""
        if v.isEmpty { return t?.name ?? "Tool" }
        if v == "Analyzed" { v = "Read" } else if v == "Read" { v = "Read board" }
        if running { return present[t?.verb ?? ""] ?? v }
        return v
    }

    static func summary(_ item: Item) -> String {
        if item.kind == "thought" {
            let line = item.body.split(separator: "\n").first.map(String.init) ?? ""
            return line.replacingOccurrences(of: "**", with: "")
        }
        if item.tool?.verb == "Waiting" { return "for board messages" }
        return item.tool?.summary ?? ""
    }

    /// A step that only waits (for the board, for a timer): the agent is idle meanwhile.
    static func waits(_ item: Item) -> Bool {
        guard let t = item.tool else { return false }
        return t.name == "swarm_wait" || ["Waiting", "Timed", "Scheduled"].contains(t.verb ?? "")
    }

    /// System notes arrive in English.
    static func note(_ text: String) -> String {
        if let r = text.range(of: " timer: Timer has expired") { return "Timer ended: " + text[..<r.lowerBound] }
        if text.hasSuffix(" finished") { return "Background task finished: " + text.dropLast(9) }
        return text
    }

    /// The assignment a new member receives, without the line agy puts in front of it.
    static func inbox(_ text: String) -> String {
        text.replacingOccurrences(of: #"^You have just started\. Your assignment \(recorded on the board as #\d+ for @[^)]*\):\s*"#,
                                  with: "", options: .regularExpression)
    }

    static func icon(_ item: Item) -> String {
        item.kind == "thought" ? "lightbulb" : (item.tool?.icon ?? "build")
    }

    static func phrase(_ item: Item) -> String {
        if let m = item.tool?.member, !m.isEmpty { return "Started \(m)" }
        let s = summary(item)
        // agy's summary of a board read already starts with "board".
        if item.tool?.verb == "Read", s.hasPrefix("board") { return "Read " + s }
        return s.isEmpty ? verb(item) : verb(item) + " " + s
    }

    static func span(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s)s" }
        if s < 3600 { return s % 60 == 0 ? "\(s / 60)m" : "\(s / 60)m \(s % 60)s" }
        return (s % 3600) / 60 == 0 ? "\(s / 3600)h" : "\(s / 3600)h \((s % 3600) / 60)m"
    }
}

struct StepRef: Identifiable, Equatable {
    let item: Item
    let sessionID: String
    var id: String { item.id }
}

/// Mac: a step over the dimmed window, closed by its button, Esc, or a click outside.
struct StepModal: View {
    let step: StepRef
    let close: () -> Void

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(0.2)
                    .contentShape(.rect)
                    .onTapGesture(perform: close)
                StepDetail(item: step.item, sessionID: step.sessionID)
                    .id(step.id)
                    .frame(width: min(720, geo.size.width - 80), height: min(820, geo.size.height - 80))
                    .clipShape(.rect(cornerRadius: 16))
                    .overlay(alignment: .topTrailing) {
                        Button(action: close) {
                            Sym("close", size: 18).foregroundStyle(Color.ink2)
                                .frame(width: 30, height: 30).background(Color.bubble, in: .circle)
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.cancelAction)
                        .accessibilityLabel("Close")
                        .padding(14)
                    }
                    .shadow(color: .black.opacity(0.18), radius: 30, y: 8)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
    }
}

/// One step in full: the command and its output, or the whole thought.
struct StepDetail: View {
    @Environment(AppModel.self) private var model
    let item: Item
    let sessionID: String
    @State private var full: Item?

    private var shown: Item { full ?? item }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Sym(StepText.icon(item), size: 22)
                        .frame(width: 36, height: 36)
                        .background(Color.bubble, in: .rect(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.ui(size: 17, weight: .semibold)).lineLimit(2)
                        if let sub = subtitle { Text(sub).font(.ui(size: 14)).foregroundStyle(Color.ink2) }
                    }
                }
                if shown.kind == "thought" {
                    MarkdownText(text: shown.body, size: 16)
                } else if let t = shown.tool {
                    if let c = t.command, !c.isEmpty { mono("$ " + c, dark: true) }
                    if let a = t.args, !a.isEmpty { mono(a, dark: true) }
                    if let post = t.post, !post.isEmpty {
                        MarkdownText(text: post, size: 16)
                    } else if let o = t.output, !o.isEmpty {
                        if t.command != nil || looksRaw(o) { mono(o, dark: false) } else { MarkdownText(text: o, size: 15) }
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color.paper)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .task {
            // The transcript carries a short copy of long output; fetch the whole step.
            if item.id.hasPrefix("s"), let whole = try? await model.api.item(sessionID, item.id) { full = whole }
        }
    }

    private var title: String {
        let s = StepText.summary(item)
        return item.kind == "thought" ? "Thought" : (s.isEmpty ? StepText.verb(item) : s)
    }

    private var subtitle: String? {
        guard let t = shown.tool else { return nil }
        var parts: [String] = []
        if let cwd = t.cwd, !cwd.isEmpty { parts.append(cwd.replacingOccurrences(of: #"^/Users/[^/]+"#, with: "~", options: .regularExpression)) }
        if let e = t.exit { parts.append("exit \(e)") }
        switch t.status {
        case "running": parts.append("running")
        case "failed": parts.append("failed")
        case "canceled": parts.append("canceled")
        default: break
        }
        return parts.isEmpty ? StepText.verb(item) : parts.joined(separator: ", ")
    }

    private func looksRaw(_ s: String) -> Bool {
        s.hasPrefix("{") || s.hasPrefix("[") || s.hasPrefix("Showing lines") || s.hasPrefix("Partial read")
    }

    private func mono(_ s: String, dark: Bool) -> some View {
        Text(s)
            .font(.ui(size: 13, design: .monospaced))
            .foregroundStyle(dark ? Color(white: 0.94) : Color.primary)
            .textSelection(.enabled)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(dark ? Color(white: 0.11) : Color.bubble, in: .rect(cornerRadius: 14))
    }
}
