import SwiftUI

/// Quota, agy's own settings, and where the app connects.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var base = ""
    @State private var token = ""
    @State private var usage: Usage?
    @State private var config: AgyConfig?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                if let usage {
                    ForEach(usage.groups) { group in
                        Section {
                            ForEach(group.buckets) { QuotaRow(bucket: $0) }
                        } header: {
                            Text(group.name)
                        } footer: {
                            Text(group.models)
                        }
                    }
                } else if error == nil {
                    Section("Usage") { ProgressView().frame(maxWidth: .infinity) }
                }
                if let config {
                    Section("Agent") {
                        ForEach(config.settings) { row($0) }
                    }
                    if let plugins = config.plugins, !plugins.isEmpty {
                        Section("Plugins") {
                            ForEach(plugins) { plugin in
                                Toggle(isOn: Binding(get: { plugin.enabled }, set: { toggle(plugin, $0) })) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(plugin.name)
                                        Text(plugin.parts).font(.footnote).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    Section("Antigravity CLI") {
                        LabeledContent("Version", value: config.version)
                        if !config.trusted.isEmpty {
                            DisclosureGroup("Trusted Folders") {
                                ForEach(config.trusted, id: \.self) { Text($0).font(.footnote.monospaced()) }
                            }
                        }
                    }
                }
                if let error {
                    Section { Text(error).font(.footnote).foregroundStyle(.red) }
                }
                Section("Server") {
                    TextField("Address", text: $base, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote.monospaced())
                    SecureField("Token", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    LabeledContent("Status", value: model.connected ? "Connected" : "Not connected")
                    if let e = model.lastError, !model.connected {
                        Text(e).font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("Reset to Default") {
                        base = API.defaultBase
                        token = API.defaultToken
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        if base != model.base { model.base = base }
                        if token != model.token { model.token = token }
                        dismiss()
                    }
                }
            }
            .refreshable { await load() }
            .onAppear {
                base = model.base
                token = model.token
            }
            .task { await load() }
        }
    }

    @ViewBuilder
    private func row(_ setting: AgySetting) -> some View {
        if setting.key == "defaultModel", let options = setting.options {
            modelRows(setting, ModelFamily.group(options.map { ($0.value, $0.label) }))
        } else if let options = setting.options {
            Picker(setting.label, selection: Binding(get: { setting.choice }, set: { save(setting.key, $0) })) {
                ForEach(options, id: \.value) { Text($0.label).tag($0.value) }
            }
        } else {
            Toggle(setting.label, isOn: Binding(get: { setting.on }, set: { save(setting.key, $0) }))
        }
    }

    /// The default model as two pickers: the model, then its effort.
    @ViewBuilder
    private func modelRows(_ setting: AgySetting, _ families: [ModelFamily]) -> some View {
        let family = families.first { $0.variants.contains { $0.value == setting.choice } }
        let effort = family?.variants.first { $0.value == setting.choice }?.effort
        Picker(setting.label, selection: Binding(
            get: { family?.name ?? "" },
            set: { name in
                if let f = families.first(where: { $0.name == name }) { save(setting.key, f.closest(to: effort).value) }
            }
        )) {
            ForEach(families, id: \.name) { Text($0.name).tag($0.name) }
        }
        if let family, family.variants.contains(where: { $0.effort != nil }) {
            Picker("Default Effort", selection: Binding(get: { setting.choice }, set: { save(setting.key, $0) })) {
                ForEach(family.variants, id: \.value) { Text(ModelFamily.effortLabel($0.effort)).tag($0.value) }
            }
            .disabled(family.variants.count < 2)
        }
    }

    private func load() async {
        error = nil
        async let u = try? model.api.usage()
        do {
            config = try await model.api.config()
        } catch {
            self.error = error.localizedDescription
        }
        usage = await u
        if usage == nil, error == nil { error = "Usage unavailable" }
    }

    private func toggle(_ plugin: AgyPlugin, _ enabled: Bool) {
        if let i = config?.plugins?.firstIndex(where: { $0.name == plugin.name }) { config?.plugins?[i].enabled = enabled }
        Task {
            do {
                config = try await model.api.setPlugin(plugin.name, enabled: enabled)
                error = nil
            } catch {
                self.error = error.localizedDescription
                config = try? await model.api.config()
            }
        }
    }

    private func save(_ key: String, _ value: Any) {
        // Show the change at once; the server's answer is the truth.
        if let i = config?.settings.firstIndex(where: { $0.key == key }) {
            if let b = value as? Bool { config?.settings[i].on = b }
            if let s = value as? String { config?.settings[i].choice = s }
        }
        Task {
            do {
                config = try await model.api.setConfig(key, value)
                error = nil
            } catch {
                self.error = error.localizedDescription
                config = try? await model.api.config()
            }
        }
    }
}

/// One quota window: how much is left and when it refills.
private struct QuotaRow: View {
    let bucket: UsageBucket

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(bucket.title)
                Spacer()
                Text("\(Int((bucket.remaining * 100).rounded()))% left").foregroundStyle(.secondary).monospacedDigit()
            }
            ProgressView(value: min(1, max(0, bucket.remaining)))
                .tint(bucket.remaining < 0.15 ? .red : bucket.remaining < 0.4 ? .orange : .accentColor)
            if let reset = bucket.reset {
                Text("Resets in \(until(reset))").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}
