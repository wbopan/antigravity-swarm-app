import SwiftUI

/// An agent's Details: what fills its context, what it has cost (tokens, cache hits), when it ran.
/// Only figures: what can be done to an agent is in its menu (`AgentMenu`).
struct InfoView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let sessionID: String
    @State private var info: SessionInfo?
    @State private var error: String?

    private var summary: SessionSummary? { model.summary(sessionID) }
    private var memberPair: (swarm: SwarmDetail, member: Member)? { model.member(for: sessionID) }
    private var member: Member? { memberPair?.member }
    private var displayName: String {
        plain((summary?.title.isEmpty == false ? summary?.title : nil) ?? member?.label ?? "Info")
    }
    private var effectiveCwd: String? {
        if let cwd = info?.cwd, !cwd.isEmpty { return cwd }
        if let cwd = summary?.cwd, !cwd.isEmpty { return cwd }
        let coord = summary?.swarm ?? model.member(for: sessionID)?.swarm.id
        if let coord, coord != sessionID, let cwd = model.summary(coord)?.cwd, !cwd.isEmpty {
            return cwd
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                if let c = info?.context, c.max > 0 {
                    Section("Context") {
                        UsageBar(
                            total: compact(c.used), of: " / \(compact(c.max))",
                            trailing: "\(Int((Double(c.used) / Double(c.max) * 100).rounded()))%",
                            warn: c.used * 10 > c.max * 8,
                            scale: Double(c.max), parts: contextParts(c.groups))
                    }
                }
                if let t = info?.time, t.total > 0 {
                    Section("Time") {
                        UsageBar(
                            total: StepText.span(t.total),
                            trailing: info?.calls.map { "\($0.formatted()) calls" } ?? "",
                            parts: t.groups.map {
                                .init(name: $0.name, value: $0.seconds, text: StepText.span($0.seconds), color: Self.timeColor($0.key))
                            })
                    }
                }
                if let t = info?.tokens {
                    Section("Tokens") {
                        UsageBar(
                            total: compact(t.input + t.cached + t.output + t.thinking),
                            trailing: t.input + t.cached > 0
                                ? "Cache hit \(Int((Double(t.cached) / Double(t.input + t.cached) * 100).rounded()))%" : "",
                            parts: [
                                .init(name: "Cached", tokens: t.cached, color: .cyan),
                                .init(name: "New", tokens: t.input, color: .blue),
                                .init(name: "Thinking", tokens: t.thinking, color: .purple),
                                .init(name: "Output", tokens: t.output, color: .orange),
                            ].filter { $0.value > 0 })
                    }
                }
                Section {
                    if let m = info?.modelName ?? model.modelName(info?.model ?? summary?.model ?? member?.model) {
                        LabeledContent("Model", value: m)
                    }
                    if let cwd = effectiveCwd { LabeledContent("Folder", value: cwd) }
                    if let s = info?.source ?? summary?.source {
                        LabeledContent("Source", value: s == "app" ? "Antigravity App" : "Antigravity CLI")
                    }
                    if let ts = info?.created { LabeledContent("Started", value: stamp(ts)) }
                    if let ts = info?.updated ?? summary?.updated { LabeledContent("Last Activity", value: stamp(ts)) }
                    if let info {
                        LabeledContent("Messages", value: "\(info.messages)")
                        LabeledContent("Steps", value: "\(info.steps)")
                    }
                } header: {
                    Text("Conversation")
                } footer: {
                    Text(sessionID).font(.caption.monospaced()).textSelection(.enabled)
                }
                if info == nil {
                    Section {
                        if let error {
                            Text(error).font(.footnote).foregroundStyle(.red)
                        } else {
                            ProgressView().frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            .navigationTitle(displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
            .refreshable { await load() }
            .task { await load() }
        }
        .presentationDetents([.large])
    }

    /// Each kind the runner reports, in its order; one color per kind, shared with Time where they mean the same.
    private func contextParts(_ groups: [SessionInfo.Group]) -> [UsageBar.Part] {
        groups.map { .init(name: $0.name, tokens: $0.tokens, color: Self.contextColor($0.key)) }
    }

    static func contextColor(_ key: String?) -> Color {
        [
            "system": .gray, "tools": .green, "skills": .mint, "rules": .pink, "summary": .yellow,
            "user": .indigo, "thinking": .purple, "replies": .blue, "results": .orange, "notices": .brown,
        ][key ?? ""] ?? Color(.systemGray3)
    }

    static func timeColor(_ key: String) -> Color {
        ["first_token": .yellow, "thinking": .purple, "output": .blue, "tools": .orange, "retries": .red][key] ?? Color(.systemGray3)
    }

    private func load() async {
        do {
            info = try await model.api.info(sessionID)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// A total, one segmented bar and a legend that wraps: what a budget holds, at a glance.
struct UsageBar: View {
    struct Part: Hashable {
        var name: String
        var value: Double
        var text: String
        var color: Color

        init(name: String, value: Double, text: String, color: Color) {
            self.name = name
            self.value = value
            self.text = text
            self.color = color
        }

        init(name: String, tokens: Int, color: Color) {
            self.init(name: name, value: Double(tokens), text: compact(tokens), color: color)
        }
    }

    var total: String
    var of: String = ""
    var trailing: String
    var warn = false
    /// What the full bar stands for; the parts' sum when nil.
    var scale: Double? = nil
    var parts: [Part]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                HStack(spacing: 0) {
                    Text(total).fontWeight(.semibold)
                    Text(of).foregroundStyle(.secondary)
                }
                Spacer()
                Text(trailing).foregroundStyle(warn ? .orange : .secondary)
            }
            .monospacedDigit()
            bar
            FlowLayout(spacing: 14, lineSpacing: 4) {
                ForEach(parts, id: \.self) { p in
                    HStack(spacing: 6) {
                        Circle().fill(p.color).frame(width: 8, height: 8)
                        Text(p.name).foregroundStyle(.secondary)
                        Text(p.text)
                    }
                    .lineLimit(1)
                }
            }
            .font(.subheadline)
            .monospacedDigit()
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private var bar: some View {
        let whole = max(1e-9, scale ?? parts.reduce(0) { $0 + $1.value })
        return GeometryReader { geo in
            let room = geo.size.width - CGFloat(max(0, parts.count - 1)) * 2
            HStack(spacing: 2) {
                ForEach(parts, id: \.self) { p in
                    p.color.frame(width: p.value > 0 ? max(3, room * min(1, p.value / whole)) : 0)
                }
                Spacer(minLength: 0)
            }
        }
        .frame(height: 8)
        .background(Color(.tertiarySystemFill))
        .clipShape(Capsule())
    }
}

/// Lays its views out left to right and starts a new line when the next one would not fit.
struct FlowLayout: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = place(subviews, width: proposal.width ?? .infinity)
        let width = frames.map(\.maxX).max() ?? 0
        return CGSize(width: proposal.width ?? width, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, place(subviews, width: bounds.width)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       proposal: ProposedViewSize(frame.size))
        }
    }

    private func place(_ subviews: Subviews, width: CGFloat) -> [CGRect] {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += line + lineSpacing
                line = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            line = max(line, size.height)
        }
        return frames
    }
}
