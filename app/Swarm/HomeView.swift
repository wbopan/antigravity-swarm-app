import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Where the app opens: native top bar plus the shared WebView hosting the new-conversation surface.
struct HomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    let host: ChatWebHost
    let open: (String) -> Void

    @State private var error: String?
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var previewImages: PreviewRequest?
    @State private var hostOwnerID = UUID()

    private var active: [SessionSummary] {
        model.sessions.filter { s in
            let state = model.agentState(s.id)
            return state?.isBusy == true || state == .asking
        }.prefix(4).map { $0 }
    }

    private var syncToken: Int {
        var h = Hasher()
        h.combine(model.newMode)
        h.combine(model.newFolder)
        h.combine(model.newModel)
        h.combine(model.meta?.model)
        h.combine(model.meta?.models)
        h.combine(model.meta?.claudeModels)
        h.combine(model.meta?.claudeModel)
        h.combine(model.meta?.folders)
        h.combine(active)
        h.combine(error)
        h.combine(model.connected)
        h.combine(model.connectionTrouble)
        h.combine(model.lastError)
        return h.finalize()
    }

    var body: some View {
        let _ = Perf.count("body.HomeView")
        ChatWebView(host: host)
            .ignoresSafeArea(.container, edges: [.top, .bottom])
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .background(Color.paper.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .photosPicker(isPresented: $showPhotos, selection: $photos, maxSelectionCount: ImagePrep.maxAttachments, matching: .images)
            .onChange(of: photos) { _, items in
                guard !items.isEmpty else { return }
                photos = []
                Task { await stagePhotos(items) }
            }
            .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result {
                    Task { await stageFiles(urls) }
                }
            }
            .sheet(item: $previewImages) { req in
                MediaPreviewSheet(urls: req.urls, initialIndex: req.index)
                    .environment(model)
                    .sheetSize()
            }
            .onChange(of: nav.keys.signal) { _, signal in
                guard let signal, nav.current == nil else { return }
                switch signal.value {
                case .focus: host.sendCommand("focus")
                case .attach: showFiles = true
                case .queue: host.sendCommand("submitSteer")
                default: break
                }
            }
            .onAppear {
                host.topInset = 0
                host.claimOwner(hostOwnerID)
                bindHost()
                pushHome()
                nav.syncPaneHostVisibility()
                // New Chat, and Home itself wherever typing needs no on-screen keyboard (launch, the
                // last chat closed): the cursor waits in the composer, as when a chat opens.
                let keyboard = HardwareKeyboard.isConnected && UserDefaults.standard.string(forKey: "cycle") == nil
                if nav.keys.focusHome || keyboard || UserDefaults.standard.bool(forKey: "focus") {
                    nav.keys.focusHome = false
                    host.sendCommand("focus")
                }
                if let menu = UserDefaults.standard.string(forKey: "menu") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { host.sendCommand("openMenu", payload: menu) }
                }
            }
            .onChange(of: syncToken) { _, _ in
                if nav.current == nil { pushHome() }
            }
            .onDisappear {
                host.releaseOwner(hostOwnerID, hide: false)
            }
            .toolbar {
                if nav.hasDrawer {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { nav.toggle() } label: { RoundIcon(symbol: RoundIcon.chats) }
                            .buttonBorderShape(.circle)
                            .accessibilityLabel("Chats")
                    }
                }
            }
    }

    private func bindHost() {
        host.apiProvider = { [model] in model.api }
        host.mentionProvider = Mentions.provider(model)
        host.onAction = { action in
            handleWebAction(action)
        }
        host.onReloadReady = {
            if nav.current == nil { pushHome() }
        }
        host.onInteraction = { [nav] in
            nav.keys.paneFocused = false
        }
    }

    private func pushHome() {
        let shownError = error ?? (!model.connected && model.connectionTrouble ? model.lastError : nil)
        host.setHome(
            mode: model.newMode,
            folders: model.meta?.folders ?? [],
            selectedFolder: model.newFolder,
            model: model.newModel ?? model.newDefaultModel,
            models: model.newModels,
            engines: engines,
            machine: model.meta?.machine ?? "",
            active: active,
            sending: false,
            error: shownError,
            draft: model.drafts[""] ?? ""
        )
    }

    /// Antigravity, and Claude Code when the runner offers it, each with the model chosen for it.
    private var engines: [HomeEngine] {
        let meta = model.meta
        var list = [HomeEngine(mode: "chat", name: "Antigravity", models: meta?.models ?? [],
                               model: model.newMode == "chat" ? (model.newModel ?? meta?.model) : meta?.model)]
        if let claude = meta?.claudeModels, !claude.isEmpty {
            list.append(HomeEngine(mode: "claude", name: "Claude Code", models: claude,
                                   model: model.newMode == "claude" ? (model.newModel ?? meta?.claudeModel) : meta?.claudeModel))
        }
        return list
    }

    private func handleWebAction(_ action: WebAction) {
        switch action {
        case .createSession(let mode, let folder, let modelChoice, let rawText, let incoming):
            model.newMode = mode
            model.newFolder = folder.isEmpty ? nil : folder
            if let m = modelChoice, !m.isEmpty { model.newModel = m }
            start(rawText: rawText, incoming: incoming)

        case .send(let rawText, _, _, let incoming):
            start(rawText: rawText, incoming: incoming)

        case .setModel(let m):
            if !m.isEmpty { model.newModel = m }

        case .setMode(let mode):
            model.newMode = mode

        case .setFolder(let folder):
            model.newFolder = folder.isEmpty ? nil : folder

        case .openSession(let sid):
            if !sid.isEmpty { open(sid) }

        case .pickPhotos:
            showPhotos = true

        case .pickFiles:
            showFiles = true

        case .previewImage(let urls, let index):
            previewImages = PreviewRequest(urls: urls, index: index)

        case .draftChanged(_, let text):
            model.drafts[""] = text

        case .copyText(let text):
            UIPasteboard.general.string = text

        case .openLink(let url):
            UIApplication.shared.open(url)

        default:
            break
        }
    }

    /// The new conversation opens at once with the message as "Sending"; the runner makes it in the
    /// background (`AppModel.startNew`).
    private func start(rawText: String, incoming: [IncomingAttachment]) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = incoming.compactMap { $0.resolve() }
        guard !text.isEmpty || !files.isEmpty else { return }
        error = nil
        let id = model.startNew(text: text, attachments: files)
        model.drafts[""] = ""
        host.sendCommand("clearDraft")
        open(id)
    }

    private func stagePhotos(_ items: [PhotosPickerItem]) async {
        let attachments = await ImagePrep.photos(items)
        guard nav.current == nil else { return }
        host.stage(attachments)
    }

    private func stageFiles(_ urls: [URL]) async {
        let attachments = await ImagePrep.files(urls)
        guard nav.current == nil else { return }
        host.stage(attachments)
    }
}
