import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct PreviewRequest: Identifiable {
    let id = UUID()
    let urls: [String]
    let index: Int
}

/// One conversation. The native shell owns the navigation bar, toolbar, sheets and pickers;
/// `ChatWebHost` renders the scrollable transcript and floating Liquid Glass composer.
@MainActor
final class OwnHost {
    lazy var host = ChatWebHost()
}

struct ChatView: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    let sessionID: String
    @Binding var path: [Route]
    private let sharedHost: ChatWebHost?
    /// A member's conversation in the pane beside its swarm: no navigation bar of its own.
    private let inPane: Bool
    /// This chat's own web view when none is shared, made on first use. A view keeps its state
    /// when the stack hands it a different `sharedHost`, so this must not depend on the first one.
    @State private var own = OwnHost()

    @State private var showMembers = false
    @State private var showInfo = UserDefaults.standard.bool(forKey: "info")
    @State private var shown = 80
    /// A member this chat's next message goes to instead (⇧⌘2).
    @State private var target: Member?
    @State private var picking = false
    @State private var selectedStep: Item?
    @State private var previewImages: PreviewRequest?
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var photos: [PhotosPickerItem] = []

    // Diffing snapshot so streaming updates push compact throttled `patch` messages.
    @State private var lastSessionID: String?
    @State private var lastShown = 80
    @State private var lastHadDetail = false
    @State private var lastFirstItemID: String?
    @State private var lastItems: [String: Item] = [:]
    @State private var lastSnapshot: SessionSnapshot?

    init(sessionID: String, path: Binding<[Route]>, sharedHost: ChatWebHost?, inPane: Bool = false) {
        self.sessionID = sessionID
        _path = path
        self.sharedHost = sharedHost
        self.inPane = inPane
    }

    private var host: ChatWebHost { sharedHost ?? own.host }

    /// The conversation picked from the list, not a member opened from inside it.
    private var atRoot: Bool { path.isEmpty }

    private var detail: SessionDetail? { model.details[sessionID] }
    private var state: SessionState? { detail?.state }
    private var summary: SessionSummary? { model.summary(sessionID) }
    private var swarm: SwarmDetail? { model.swarm(for: sessionID) }

    private struct SessionSnapshot: Equatable {
        var title: String
        var state: String
        var working: Bool
        var question: Question?
        var error: String?
        var readOnly: Bool
        var model: String?
        var models: [ModelInfo]
        var target: Member?
        var members: [Member]
        var hasOlder: Bool
    }

    private var syncToken: Int {
        var h = Hasher()
        h.combine(sessionID)
        h.combine(shown)
        h.combine(detail != nil)
        h.combine(detail?.items)
        h.combine(detail?.state)
        h.combine(detail?.hasOlder)
        h.combine(detail?.oldestId)
        h.combine(swarm?.members)
        h.combine(target)
        h.combine(summary?.title)
        h.combine(model.connected)
        h.combine(model.failed[sessionID])
        h.combine(model.lastError)
        return h.finalize()
    }

    var body: some View {
        if inPane {
            chat.ignoresSafeArea(.container, edges: .bottom)
        } else {
            chat
                .ignoresSafeArea(.container, edges: [.top, .bottom])
                .navigationTitle(summary?.title ?? "")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
        }
    }

    /// Members go to the pane beside the conversation where there is one (iPad, Mac), else to a sheet.
    private var usesPane: Bool { nav.split && !inPane }

    private func toggleMembers() {
        if usesPane { nav.togglePane() } else { showMembers.toggle() }
    }

    private var chat: some View {
        ChatWebView(host: host)
            .background(Color.paper.ignoresSafeArea())
            .sheet(isPresented: $showMembers) {
                if let swarm {
                    MembersView(swarmID: swarm.id, current: sessionID) { open($0) }
                        .presentationDetents([.large, .medium])
                        .presentationDragIndicator(.visible)
                        .sheetClose().environment(model).environment(nav).sheetSize()
                }
            }
            .sheet(isPresented: $showInfo) {
                InfoView(sessionID: sessionID).environment(model).environment(nav).sheetSize()
            }
            .sheet(item: $selectedStep) { item in
                StepDetail(item: item, sessionID: sessionID).environment(model)
            }
            .sheet(item: $previewImages) { req in
                MediaPreviewSheet(urls: req.urls, initialIndex: req.index)
                    .environment(model)
                    .sheetSize()
            }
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
            .onChange(of: nav.keys.signal) { _, signal in
                if let signal, !inPane, nav.active == sessionID { handle(signal.value) }
            }
            .onChange(of: nav.keys.fold) { _, fold in
                if let fold, !inPane, nav.active == sessionID { handleFold(fold.value) }
            }
            .confirmationDialog("Message", isPresented: $picking) {
                ForEach(targets) { m in
                    Button(m.name) {
                        target = m
                        host.sendCommand("setTarget", payload: ChatWebHost.serializeTarget(m))
                        host.sendCommand("focus")
                    }
                }
            }
            .onAppear {
                model.activeSessionID = sessionID
                bindHost()
                syncHost(forceFull: true)
                if UserDefaults.standard.bool(forKey: "focus") {
                    host.sendCommand("focus")
                }
                if let menu = UserDefaults.standard.string(forKey: "menu") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { host.sendCommand("openMenu", payload: menu) }
                }
            }
            .onDisappear { target = nil }
            .onChange(of: sessionID) { _, _ in
                model.activeSessionID = sessionID
                shown = 80
                showMembers = false
                target = nil
                bindHost()
                syncHost(forceFull: true)
            }
            .onChange(of: syncToken) { _, _ in
                syncHost(forceFull: false)
            }
            .task(id: sessionID) {
                model.activeSessionID = sessionID
                bindHost()
                syncHost(forceFull: true)
                await model.load(sessionID)
                syncHost(forceFull: false)
                if let sw = swarm {
                    model.prefetchWorkers(for: sw.id, excluding: sessionID)
                }
                if UserDefaults.standard.bool(forKey: "members"), swarm != nil, !nav.split { showMembers = true }
            }
    }

    // MARK: Host wiring & diff sync

    private func bindHost() {
        host.apiProvider = { [model] in model.api }
        host.onAction = { action in
            handleWebAction(action)
        }
    }

    private func computedStatus() -> (state: String, error: String?) {
        if let st = detail?.state {
            if st.question != nil { return ("asking", nil) }
            if st.working { return ("working", nil) }
            return ("idle", nil)
        }
        if let e = model.lastError, !model.connected { return ("error", e) }
        if let e = model.failed[sessionID] { return ("error", e) }
        return ("loading", nil)
    }

    private func syncHost(forceFull: Bool) {
        let allItems = detail?.items ?? []
        let visible = Array(allItems.suffix(shown))
        let hasOlder = (detail?.hasOlder ?? false) || (allItems.count > visible.count)
        let (statusText, errorText) = computedStatus()
        let title = plain(summary?.title ?? "")
        let working = detail?.state.working ?? false
        let question = detail?.state.question
        let readOnly = detail?.state.canSend == false
        let currentModel = detail?.state.model ?? summary?.model
        let models = detail?.state.models ?? []
        let members = swarm?.members ?? []

        let snapshot = SessionSnapshot(
            title: title,
            state: statusText,
            working: working,
            question: question,
            error: errorText,
            readOnly: readOnly,
            model: currentModel,
            models: models,
            target: target,
            members: members,
            hasOlder: hasOlder
        )

        let hasDetail = detail != nil
        let firstID = visible.first?.id
        let prependedOlder = lastSessionID == sessionID && lastHadDetail && hasDetail
            && lastFirstItemID != nil && firstID != nil && firstID != lastFirstItemID
        let needsFull = forceFull
            || !host.isReady
            || lastSessionID != sessionID
            || lastShown != shown
            || prependedOlder
            || (!lastHadDetail && hasDetail)

        if needsFull {
            let isWorker = summary?.isWorker ?? false
            let placeholder = target.map { "Message \($0.name)" } ?? (isWorker ? "Message \(title)" : "Reply")
            host.setSession(
                sessionId: sessionID,
                title: title,
                state: statusText,
                working: working,
                loading: statusText == "loading",
                placeholder: placeholder,
                question: question,
                error: errorText,
                readOnly: readOnly,
                isWorker: isWorker,
                model: currentModel,
                models: models,
                target: target,
                items: visible,
                members: members,
                hasOlder: hasOlder,
                draft: model.drafts[sessionID] ?? ""
            )
            lastSessionID = sessionID
            lastShown = shown
            lastHadDetail = hasDetail
            lastFirstItemID = firstID
            lastItems = Dictionary(uniqueKeysWithValues: visible.map { ($0.id, $0) })
            lastSnapshot = snapshot
            return
        }

        // Incremental patch for same session
        var fields: [String: Any] = [:]
        if let prev = lastSnapshot {
            if prev.title != snapshot.title { fields["title"] = snapshot.title }
            if prev.state != snapshot.state {
                fields["state"] = snapshot.state
                fields["loading"] = (snapshot.state == "loading")
            }
            if prev.working != snapshot.working { fields["working"] = snapshot.working }
            if prev.question != snapshot.question {
                fields["question"] = snapshot.question.map(ChatWebHost.serializeQuestion) ?? NSNull()
            }
            if prev.error != snapshot.error { fields["error"] = snapshot.error ?? NSNull() }
            if prev.readOnly != snapshot.readOnly { fields["readOnly"] = snapshot.readOnly }
            if prev.model != snapshot.model { fields["model"] = snapshot.model ?? "" }
            if prev.models != snapshot.models {
                fields["models"] = snapshot.models.map { ["id": $0.id, "name": $0.label] }
            }
            if prev.target != snapshot.target {
                fields["target"] = snapshot.target.map(ChatWebHost.serializeTarget) ?? NSNull()
            }
            if prev.members != snapshot.members {
                fields["members"] = snapshot.members.map(ChatWebHost.serializeMember)
            }
            if prev.hasOlder != snapshot.hasOlder { fields["hasOlder"] = snapshot.hasOlder }
        }

        let currentByID = Dictionary(uniqueKeysWithValues: visible.map { ($0.id, $0) })
        let upsert = visible.filter { lastItems[$0.id] != $0 }
        let remove = lastItems.keys.filter { currentByID[$0] == nil }

        if !fields.isEmpty || !upsert.isEmpty || !remove.isEmpty {
            host.enqueuePatch(sessionId: sessionID, fields: fields, upsert: upsert, remove: remove)
            lastItems = currentByID
            lastSnapshot = snapshot
        }
    }

    // MARK: JS -> Swift action handling

    private func handleWebAction(_ action: WebAction) {
        switch action {
        case .send(let rawText, let mode, let incoming):
            let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            let files = incoming.compactMap { $0.resolve() }
            guard !text.isEmpty || !files.isEmpty else { return }
            let to = target?.conversation ?? sessionID
            target = nil
            model.drafts[sessionID] = ""
            // Enter = steer (invert: false), Cmd+Enter = queue (invert: true).
            let invert = (mode == "queue")
            Task { await model.send(to, text: text, attachments: files, invert: invert) }

        case .createSession:
            break

        case .stop:
            Task { await model.cancel(sessionID) }

        case .retry(let itemId):
            Task { await model.retry(itemId) }

        case .discard(let itemId):
            model.discard(itemId)

        case .loadOlder:
            shown += 80
            if let d = detail, d.hasOlder, d.items.count < shown {
                Task { await model.loadOlder(sessionID) }
            }

        case .setModel(let m):
            guard !m.isEmpty else { return }
            Task { await model.setModel(sessionID, model: m) }

        case .setMode, .setFolder:
            break

        case .openSession(let sid):
            if sid != sessionID { nav.open(sid) }

        case .answer(let questionId, let value):
            let q = detail?.state.question ?? Question(id: questionId, title: "", options: [])
            Task { await model.answer(q, option: value, in: sessionID) }

        case .openStep(let itemId):
            if let item = detail?.items.first(where: { $0.id == itemId }) {
#if targetEnvironment(macCatalyst)
                // Esc must reach the modal, not the composer (where it would stop the run).
                host.webView.resignFirstResponder()
                withAnimation(.easeOut(duration: 0.15)) { nav.step = StepRef(item: item, sessionID: sessionID) }
#else
                selectedStep = item
#endif
            }

        case .openMember(let sid):
            guard !sid.isEmpty, sid != sessionID else { return }
            showMembers = false
            if usesPane { nav.showMember(sid) } else { path.append(.session(sid)) }

        case .clearTarget:
            target = nil

        case .pickPhotos:
            showPhotos = true

        case .pickFiles:
            showFiles = true

        case .previewImage(let urls, let index):
            previewImages = PreviewRequest(urls: urls, index: index)

        case .draftChanged(let sid, let text):
            model.drafts[sid.isEmpty ? sessionID : sid] = text

        case .copyText(let text):
            UIPasteboard.general.string = text
        }
    }

    // MARK: Native pickers -> staged draft attachments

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

    // MARK: Toolbar & navigation helpers

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if atRoot, nav.hasDrawer {
            ToolbarItem(placement: .topBarLeading) {
                Button { nav.toggle() } label: { RoundIcon(symbol: "menu") }.accessibilityLabel("Chats")
            }
        }
        ToolbarItem(placement: .principal) {
            Button { showInfo = true } label: {
                VStack(spacing: 0) {
                    HStack(spacing: 4) {
                        Text(plain(summary?.title ?? "")).font(.ui(size: 16, weight: .semibold)).lineLimit(1)
                        Sym("chevron_right", size: 16).foregroundStyle(Color.ink2)
                    }
                    if let sub = subtitle {
                        Text(sub).font(.ui(size: 12)).foregroundStyle(Color.ink2).lineLimit(1)
                    }
                }
                .frame(maxWidth: 220)
            }
            .foregroundStyle(.primary)
        }
#if targetEnvironment(macCatalyst)
        // The Mac's title bar shows the plain title, not the button above: details get their own.
        ToolbarItem(placement: .primaryAction) {
            Button { showInfo = true } label: { RoundIcon(symbol: "info") }
                .accessibilityLabel("Details")
        }
#endif
        if let swarm {
            ToolbarItem(placement: .primaryAction) {
                Button { toggleMembers() } label: {
                    RoundIcon(symbol: "hive")
                        .overlay(alignment: .topTrailing) {
                            if swarm.members.contains(where: { $0.state == "working" || $0.state == "asking" }) {
                                Circle().fill(swarm.members.contains { $0.state == "asking" } ? Color.orange : .green)
                                    .frame(width: 8, height: 8)
                            }
                        }
                }
                .accessibilityLabel("Agents")
            }
        }
    }

    private var subtitle: String? {
        guard let s = summary else { return nil }
        if s.isWorker {
            let m = swarm?.members.first(where: { $0.conversation == sessionID })?.model ?? s.model
            return model.modelName(m)
        }
        return s.folderName
    }

    /// Who ⇧⌘2 can message from here: the swarm's live members other than this chat.
    private var targets: [Member] {
        (swarm?.members ?? []).filter {
            $0.conversation != nil && $0.conversation != sessionID && !["stopped", "killed"].contains($0.state)
        }
    }

    private func handle(_ command: ChatCommand) {
        switch command {
        case .members: if swarm != nil { toggleMembers() }
        case .details: showInfo.toggle()
        case .focus: host.sendCommand("focus")
        case .attach: showFiles = true
        case .queue: host.sendCommand("submitQueue")
        case .stop: Task { await model.cancel(sessionID) }
        case .messageMember: if !targets.isEmpty { picking = true }
        }
    }

    private func handleFold(_ command: FoldCommand) {
        switch command {
        case .toggleLatest: host.sendCommand("toggleFold", payload: "toggleLatest")
        case .expandAll: host.sendCommand("toggleFold", payload: "expandAll")
        case .collapseAll: host.sendCommand("toggleFold", payload: "collapseAll")
        }
    }

    private func open(_ member: Member) {
        guard let conv = member.conversation, conv != sessionID else { return }
        showMembers = false
        if usesPane { nav.showMember(conv) } else { path.append(.session(conv)) }
    }
}
