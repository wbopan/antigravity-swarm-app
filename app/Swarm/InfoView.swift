import SwiftUI

/// Everything about one conversation: what fills its context, what it has cost, when it ran.
struct InfoView: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    @Environment(\.dismiss) private var dismiss
    let sessionID: String
    @State private var info: SessionInfo?
    @State private var error: String?
    @AppStorage("showEvents") private var showEvents = false
    @AppStorage("hideThinking") private var hideThinking = true

    private var summary: SessionSummary? { model.summary(sessionID) }

    var body: some View {
        NavigationStack {
            Form {
                Section("Display") {
                    Toggle("Hide Finished Thinking", isOn: $hideThinking)
                    Toggle("Show Events", isOn: $showEvents)
                }
                if let c = info?.context, c.max > 0 {
                    Section("Context") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("\(compact(c.used)) of \(compact(c.max))")
                                Spacer()
                                Text("\(Int((Double(c.used) / Double(c.max) * 100).rounded()))% used")
                                    .foregroundStyle(.secondary).monospacedDigit()
                            }
                            ProgressView(value: min(1, Double(c.used) / Double(c.max)))
                                .tint(c.used * 10 > c.max * 8 ? .orange : .accentColor)
                        }
                        .padding(.vertical, 4)
                        ForEach(c.groups, id: \.self) { g in
                            LabeledContent(g.name, value: compact(g.tokens))
                        }
                    }
                }
                if let t = info?.tokens {
                    Section("Tokens") {
                        LabeledContent("Input", value: compact(t.input + t.cached))
                        LabeledContent("Cached Input", value: compact(t.cached))
                        LabeledContent("Output", value: compact(t.output))
                        LabeledContent("Thinking", value: compact(t.thinking))
                        if let calls = info?.calls { LabeledContent("Model Calls", value: "\(calls)") }
                    }
                }
                Section("Conversation") {
                    if let m = info?.modelName ?? (info?.model ?? summary?.model).map(prettyModel) {
                        LabeledContent("Model", value: m)
                    }
                    if let cwd = info?.cwd ?? summary?.cwd { LabeledContent("Folder", value: cwd) }
                    if let s = info?.source ?? summary?.source {
                        LabeledContent("Source", value: s == "app" ? "Antigravity App" : "Antigravity CLI")
                    }
                    if let ts = info?.created { LabeledContent("Started", value: stamp(ts)) }
                    if let ts = info?.updated ?? summary?.updated { LabeledContent("Last Activity", value: stamp(ts)) }
                    if let info {
                        LabeledContent("Messages", value: "\(info.messages)")
                        LabeledContent("Steps", value: "\(info.steps)")
                    }
                    if let g = info?.generating, g > 0 { LabeledContent("Model Time", value: StepText.span(g)) }
                    if let f = info?.firstToken, f > 0 { LabeledContent("First Token", value: String(format: "%.1fs", f)) }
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
                Section {
                    if let s = summary, !s.isWorker {
                        Button(s.isPinned ? "Unpin" : "Pin") {
                            Task { await model.organize(sessionID, ["pinned": !s.isPinned]) }
                        }
                        Button("Archive") {
                            Task { await model.organize(sessionID, ["archived": true]) }
                            dismiss()
                            nav.home()
                        }
                    }
                    Button("Copy ID") { UIPasteboard.general.string = sessionID }
                } footer: {
                    Text(sessionID).font(.caption.monospaced())
                }
            }
            .navigationTitle(plain(summary?.title ?? "Info"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .refreshable { await load() }
            .task { await load() }
        }
        .presentationDetents([.large])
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
