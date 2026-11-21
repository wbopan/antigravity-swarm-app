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

    @State private var sending = false
    @State private var error: String?
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var previewImages: PreviewRequest?

    private var active: [SessionSummary] {
        model.sessions.filter { $0.working || $0.waitingOnYou }.prefix(4).map { $0 }
    }

    private var syncToken: Int {
        var h = Hasher()
        h.combine(model.newSwarm)
        h.combine(model.newFolder)
        h.combine(model.newModel)
        h.combine(model.meta?.model)
        h.combine(model.meta?.models)
        h.combine(model.meta?.folders)
        h.combine(active)
        h.combine(sending)
        h.combine(error)
        h.combine(model.connected)
        h.combine(model.lastError)
        return h.finalize()
    }

    var body: some View {
        ChatWebView(host: host)
            .ignoresSafeArea(.container, edges: [.top, .bottom])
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
                model.activeSessionID = nil
                bindHost()
                pushHome()
                if nav.keys.focusHome || UserDefaults.standard.bool(forKey: "focus") {
                    nav.keys.focusHome = false
                    host.sendCommand("focus")
                }
                if let menu = UserDefaults.standard.string(forKey: "menu") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { host.sendCommand("openMenu", payload: menu) }
                }
            }
            .onChange(of: syncToken) { _, _ in
                pushHome()
            }
            .toolbar {
                if nav.hasDrawer {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { nav.toggle() } label: { RoundIcon(symbol: "menu") }.accessibilityLabel("Chats")
                    }
                }
            }
    }

    private func bindHost() {
        host.apiProvider = { [model] in model.api }
        host.onAction = { action in
            handleWebAction(action)
        }
    }

    private func pushHome() {
        let shownError = error ?? (!model.connected ? model.lastError : nil)
        host.setHome(
            mode: model.newSwarm ? "swarm" : "chat",
            folders: model.meta?.folders ?? [],
            selectedFolder: model.newFolder,
            model: model.newModel ?? model.meta?.model,
            models: model.meta?.models ?? [],
            active: active,
            sending: sending,
            error: shownError
        )
    }

    private func handleWebAction(_ action: WebAction) {
        switch action {
        case .createSession(let mode, let folder, let modelChoice, let rawText, let incoming):
            model.newSwarm = (mode == "swarm")
            model.newFolder = folder.isEmpty ? nil : folder
            if let m = modelChoice, !m.isEmpty { model.newModel = m }
            start(rawText: rawText, incoming: incoming)

        case .send(let rawText, _, let incoming):
            start(rawText: rawText, incoming: incoming)

        case .setModel(let m):
            if !m.isEmpty { model.newModel = m }

        case .setMode(let mode):
            model.newSwarm = (mode == "swarm")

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

        default:
            break
        }
    }

    private func start(rawText: String, incoming: [IncomingAttachment]) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = incoming.compactMap { $0.resolve() }
        guard !text.isEmpty || !files.isEmpty, !sending else { return }
        sending = true
        error = nil
        pushHome()
        Task {
            do {
                let id = try await model.create(text: text, attachments: files)
                model.drafts[""] = ""
                host.sendCommand("clearDraft")
                open(id)
            } catch {
                self.error = error.localizedDescription
            }
            sending = false
            pushHome()
        }
    }

    private func stagePhotos(_ items: [PhotosPickerItem]) async {
        var staged: [(id: String, attachment: Attachment)] = []
        for item in items.prefix(ImagePrep.maxAttachments) {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let mime = ImagePrep.sniffMIME(data) ?? "image/jpeg"
            let name = ImageCounter.nextName(prefix: "photo", ext: mime == "image/png" ? "png" : "jpg")
            if let att = await ImagePrep.normalizeAsync(data: data, name: name, mime: mime) {
                let id = ChatMediaCache.shared.saveDraft(att)
                staged.append((id, att))
            }
        }
        host.appendAttachments(staged)
    }

    private func stageFiles(_ urls: [URL]) async {
        var staged: [(id: String, attachment: Attachment)] = []
        for url in urls.prefix(ImagePrep.maxAttachments) {
            let scoped = url.startAccessingSecurityScopedResource()
            let data = try? Data(contentsOf: url)
            if scoped { url.stopAccessingSecurityScopedResource() }
            guard let data else { continue }
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
                ?? ImagePrep.sniffMIME(data) ?? "application/octet-stream"
            if let att = await ImagePrep.normalizeAsync(data: data, name: url.lastPathComponent, mime: mime) {
                let id = ChatMediaCache.shared.saveDraft(att)
                staged.append((id, att))
            }
        }
        host.appendAttachments(staged)
    }
}
