import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// `-step` opens its step once per launch.
@MainActor private var launchStepShown = false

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

/// Calls `changed` when `value()` changes. What `value` reads is observed by this view alone.
private struct Watch<Value: Equatable>: View {
    let value: () -> Value
    let changed: () -> Void

    var body: some View {
        Color.clear.onChange(of: value()) { _, _ in changed() }
    }
}

struct ChatView: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    @Environment(\.colorScheme) private var colorScheme
    let sessionID: String
    private let sharedHost: ChatWebHost?
    /// A member's conversation in the pane beside its swarm: no navigation bar of its own.
    private let inPane: Bool
    /// This chat's own web view when none is shared, made on first use. A view keeps its state
    /// when the stack hands it a different `sharedHost`, so this must not depend on the first one.
    @State private var own = OwnHost()

    @State private var showInfo = UserDefaults.standard.bool(forKey: "info")
    @State private var shown = 80
    /// A member this chat's next message goes to instead (⇧⌘2).
    @State private var target: Member?
    @State private var picking = false
    @State private var selectedStep: Item?
    @State private var selectedBoard: BoardMessage?
    @State private var reasoningFrom: ReasoningTurn?
    @State private var markdown: MarkdownSource?
    @State private var previewImages: PreviewRequest?
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var photos: [PhotosPickerItem] = []

    // Diffing snapshot so streaming updates push compact throttled `patch` messages.
    @State private var lastSessionID: String?
    @State private var lastHadDetail = false
    @State private var lastDetailSnapshotVersion = 0
    @State private var lastFirstItemID: String?
    @State private var lastItems: [String: Item] = [:]
    @State private var lastSnapshot: SessionSnapshot?
    /// Tracks which session ID this view currently holds in `model.visibleSessionIDs`.
    @State private var trackedVisibleID: String?
    @State private var hostOwnerID = UUID()

    init(sessionID: String, sharedHost: ChatWebHost?, inPane: Bool = false) {
        self.sessionID = sessionID
        self.sharedHost = sharedHost
        self.inPane = inPane
    }

    private var host: ChatWebHost { sharedHost ?? own.host }

    private var detail: SessionDetail? { model.details[sessionID] }
    private var state: SessionState? { detail?.state }
    private var summary: SessionSummary? { model.summary(sessionID) }
    private var swarm: SwarmDetail? { model.swarm(for: sessionID) }
    private var member: Member? {
        swarm?.members.first(where: { $0.conversation == sessionID })
            ?? model.member(for: sessionID)?.member
    }
    /// The same name the chat list, the Overview and the worker capsule show: a worker's label, a
    /// top-level conversation's title (`model.summary`, which carries the list's).
    private var title: String {
        if let m = member, m.name != "coordinator", !m.label.isEmpty { return m.label }
        if let t = summary?.title, !t.isEmpty { return plain(t) }
        return member?.label ?? ""
    }
    private func resolvedModel(in models: [ModelInfo]) -> String? {
        for raw in [detail?.state.model, summary?.model, member?.model] {
            if let canonical = model.canonicalModelID(raw, in: models) {
                return canonical
            }
        }
        return nil
    }

    private struct SessionSnapshot: Equatable {
        var title: String
        var state: String
        var working: Bool
        var question: Question?
        var error: String?
        var readOnly: Bool
        var readOnlyText: String
        var model: String?
        var models: [ModelInfo]
        var target: Member?
        var members: [Member]
        /// Each member's state from `AppModel.agentState`, by conversation.
        var memberStates: [String: AgentState]
        /// Each member's mark from `AppModel.looks(of:)`, by member name.
        var memberLooks: [String: Look]
        var artifacts: [ArtifactSummary]
        var progress: WorkProgress?
        var hasOlder: Bool
        var refreshing: Bool
        var connection: String
        var look: Look
        var lookState: AgentState?
    }

    private var syncToken: Int {
        Perf.time("ChatView.syncToken") { computeSyncToken() }
    }

    private func computeSyncToken() -> Int {
        var h = Hasher()
        h.combine(sessionID)
        h.combine(shown)
        // The chat's transcript and state by how often they changed, not by their content: hashing
        // every item's text on each evaluation cost more than sending the change to the page.
        h.combine(model.details.revision(sessionID))
        h.combine(model.detailSnapshotVersion[sessionID] ?? 0)
        h.combine(model.isRefreshing(sessionID))
        h.combine(model.artifacts(for: sessionID))
        h.combine(model.progress(for: sessionID))
        h.combine(swarm?.members)
        h.combine(swarm?.members.map { model.agentState($0) })
        h.combine(member?.model)
        h.combine(target)
        h.combine(title)
        h.combine(summary?.model)
        h.combine(model.meta?.models)
        h.combine(model.connected)
        h.combine(model.reconnecting)
        h.combine(model.connectionTrouble)
        h.combine(model.loadedOnce)
        h.combine(model.failed[sessionID])
        h.combine(model.lastError)
        h.combine(look.shape)
        h.combine(look.face)
        h.combine(look.hex)
        h.combine(headerState)
        return h.finalize()
    }

    /// True when keyboard shortcuts should act on this chat (routing between main column and right member pane).
    private var handlesCommands: Bool {
        if inPane {
            return nav.isPaneActive && nav.paneMember == sessionID
        }
        return !nav.isPaneActive && nav.active == sessionID
    }

    var body: some View {
        let _ = Perf.count("body.ChatView")
        if inPane {
#if targetEnvironment(macCatalyst)
            chat
                .ignoresSafeArea(.container, edges: .bottom)
#else
            chat
                .ignoresSafeArea(.container, edges: [.top, .bottom])
                .ignoresSafeArea(.keyboard, edges: .bottom)
#endif
        } else {
            chat
                .ignoresSafeArea(.container, edges: [.top, .bottom])
                .ignoresSafeArea(.keyboard, edges: .bottom)
                .overlay(alignment: .top) { TopEdgeBlur(depth: headerRoom + 28) }
#if targetEnvironment(macCatalyst)
                .overlay(alignment: .top) { header }
#endif
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
#if targetEnvironment(macCatalyst)
                // The header below names the chat; the bar keeps only its buttons.
                .toolbar(removing: .title)
#endif
                // No bar fill or separator: `TopEdgeBlur` is the header's background.
                .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
                .onAppear { host.topInset = headerRoom }
        }
    }

    /// Room between the toolbar and the transcript's first line: the header sits in the toolbar's row.
    private let headerRoom: Double = 6

    /// The same look the chat list draws for this conversation: a worker's comes from its swarm's
    /// member looks (unique icons and colors), not from its own title.
    private var look: Look { model.look(of: sessionID) }

    /// What the live area's avatar shows, as in the chat list and the swarm's views.
    private var headerState: AgentState? { model.agentState(sessionID) }

#if targetEnvironment(macCatalyst)
    /// On the Mac the header capsule sits centred in the toolbar's row, laid out from the top of the
    /// safe area (the bottom of the toolbar), between the bar's round buttons on either side. On
    /// iPhone and iPad it is the toolbar's principal item instead (`toolbar`): a view laid over the
    /// bar from below never gets the tap, the navigation bar above it takes it and scrolls the
    /// transcript to the top.
    private var header: some View {
        ChatHeader(title: title, id: sessionID)
            .frame(maxWidth: 360)
            // Clear of the bar's round buttons (16 + 44.7 pt) by the gap the bar itself leaves
            // between two buttons.
            .padding(.horizontal, ChatHeader.sideInset)
            .padding(.top, -ChatHeader.lift)
            .frame(maxWidth: .infinity)
            // A chat list tap opens the chat inside the drawer's animation: without this the old and
            // new names cross-fade in the capsule for a few frames.
            .transaction(value: sessionID) { $0.animation = nil }
    }
#endif

    private func toggleMembers() {
        nav.togglePane()
    }

    private var chat: some View {
        ChatWebView(host: host)
            .background(Color.paper.ignoresSafeArea())
            .sheet(isPresented: $showInfo) {
                InfoView(sessionID: sessionID).environment(model).environment(nav).sheetSize()
            }
            .sheet(item: $selectedStep) { item in
                StepDetail(item: item, sessionID: sessionID).environment(model)
            }
            .sheet(item: $reasoningFrom) { turn in
                NavigationStack { ReasoningView(fromID: turn.id, sessionID: sessionID) }
                    .environment(model)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .sheet(item: $selectedBoard) { message in
                BoardMessageDetail(message: message)
            }
            .sheet(item: $markdown) { source in
                MarkdownSourceView(text: source.text)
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
                guard let signal else { return }
                if signal.value == .members {
                    if !inPane, nav.active == sessionID { handle(.members) }
                } else if handlesCommands {
                    handle(signal.value)
                }
            }
            .confirmationDialog("Message", isPresented: $picking) {
                ForEach(targets) { m in
                    Button(m.label) {
                        target = m
                        host.sendCommand("setTarget", payload: ChatWebHost.serializeTarget(m, look: model.look(of: m.conversation ?? m.id)))
                        host.sendCommand("focus")
                    }
                }
            }
            .onAppear {
                updateVisibleSession(to: sessionID)
                shown = model.shownItems[sessionID] ?? 80
                host.claimOwner(hostOwnerID)
                bindHost()
                host.setTheme(colorScheme == .dark ? "dark" : "light")
                syncHost(forceFull: true)
                nav.syncPaneHostVisibility()
                if UserDefaults.standard.bool(forKey: "focus") {
                    host.sendCommand("focus")
                }
                if let menu = UserDefaults.standard.string(forKey: "menu") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { host.sendCommand("openMenu", payload: menu) }
                }
            }
            .onChange(of: colorScheme) { _, next in
                host.setTheme(next == .dark ? "dark" : "light")
            }
            .onDisappear {
                host.releaseOwner(hostOwnerID, hide: inPane)
                updateVisibleSession(to: nil)
                if inPane { nav.keys.paneFocused = false }
                target = nil
            }
            .onChange(of: sessionID) { _, newID in
                updateVisibleSession(to: newID)
                shown = model.shownItems[newID] ?? 80
                target = nil
                host.claimOwner(hostOwnerID)
                bindHost()
                syncHost(forceFull: true)
            }
            // Watched from a view of its own: read in this body, every streamed item would
            // evaluate the whole chat screen (toolbar, sheets) again.
            .background(Watch(value: { syncToken }) { syncHost(forceFull: false) })
            .onChange(of: model.draftRevision) { _, _ in
                if let draft = model.drafts[sessionID], !draft.isEmpty {
                    syncHost(forceFull: true)
                }
            }
            .task(id: sessionID) {
                updateVisibleSession(to: sessionID)
                host.claimOwner(hostOwnerID)
                bindHost()
                // `onAppear` or the change of `sessionID` above already sent this chat whole; a
                // second whole send here made the page draw every switch twice.
                syncHost(forceFull: false)
                // Opening a chat puts the cursor in the composer wherever typing needs no on-screen
                // keyboard (Mac, iPad or iPhone with a keyboard attached); on touch alone the keyboard
                // would cover the transcript, so it waits for a tap.
                if !inPane, HardwareKeyboard.isConnected, UserDefaults.standard.string(forKey: "cycle") == nil {
                    host.sendCommand("focus")
                }
                await model.load(sessionID)
                syncHost(forceFull: false)
                // Launch argument for screenshots: -step <item id> opens that step's detail.
                if !inPane, !launchStepShown, let step = UserDefaults.standard.string(forKey: "step") {
                    launchStepShown = true
                    handleWebAction(.openStep(itemId: step))
                }
                if let sw = swarm {
                    model.prefetchWorkers(for: sw.id, excluding: sessionID)
                }
            }
    }

    // MARK: Host wiring & diff sync

    private func updateVisibleSession(to newID: String?) {
        guard trackedVisibleID != newID else { return }
        if let old = trackedVisibleID { model.releaseVisible(old) }
        if let newID { model.retainVisible(newID) }
        trackedVisibleID = newID
    }

    private func bindHost() {
        host.apiProvider = { [model] in model.api }
        host.mentionProvider = Mentions.provider(model)
        host.onAction = { action in
            handleWebAction(action)
        }
        host.onReloadReady = {
            syncHost(forceFull: true)
        }
        host.onInteraction = { [nav, inPane] in
            nav.keys.paneFocused = inPane
            NotificationManager.shared.recordInteraction()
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

    /// "claude" when the conversation's model is one of Claude Code's, else "chat" (Antigravity).
    private static func engine(of modelID: String?, claudeModels: [ModelInfo]) -> String {
        guard let modelID, claudeModels.contains(where: { $0.id == modelID }) else { return "chat" }
        return "claude"
    }

    /// The folder a conversation runs in, as the composer's location shows it: the last path part,
    /// or the machine's name for another machine's home ("<machine>:~").
    private static func folderLabel(_ cwd: String?) -> String {
        guard let cwd, !cwd.isEmpty else { return "" }
        var path = cwd
        if !cwd.hasPrefix("/"), !cwd.hasPrefix("~"), let colon = cwd.firstIndex(of: ":") {
            path = String(cwd[cwd.index(after: colon)...])
            if path.isEmpty || path == "~" { return String(cwd[..<colon]) }
        }
        return (path as NSString).lastPathComponent
    }

    private static func filteredTransientItems(_ transient: [Item], against committed: [Item]) -> [Item] {
        guard !transient.isEmpty else { return [] }
        let liveTail = transient.filter { $0.local == nil && $0.live == true && ($0.kind == "agent" || $0.kind == "thought") }
        // A real live model response stays within the runner's 4-item tail cap. A burst of 5+ live
        // thought/agent items (e.g. from an older runner during async `session/load` history replay)
        // must be dropped so it never floods or evicts the real transcript.
        let suppressAllLiveTail = liveTail.count > 4
        let committedByKind: [String: [String]] = {
            guard !suppressAllLiveTail, !liveTail.isEmpty else { return [:] }
            var map: [String: [String]] = [:]
            for item in committed where item.kind == "agent" || item.kind == "thought" {
                let text = item.body.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.count >= 24 {
                    map[item.kind, default: []].append(text)
                }
            }
            return map
        }()
        return transient.filter { item in
            guard item.local == nil && item.live == true && (item.kind == "agent" || item.kind == "thought") else {
                return true
            }
            if suppressAllLiveTail { return false }
            let text = item.body.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.count >= 24, let existing = committedByKind[item.kind],
               existing.contains(where: { $0.hasPrefix(text) || ($0.count >= 80 && text.hasPrefix($0)) }) {
                return false
            }
            return true
        }
    }

    private func syncHost(forceFull: Bool) {
        Perf.time("ChatView.syncHost") { runSyncHost(forceFull: forceFull) }
    }

    private func runSyncHost(forceFull: Bool) {
        let allItems = detail?.items ?? []
        let committed = allItems.filter { $0.local == nil && $0.live != true }
        let visibleCommitted = Array(committed.suffix(shown))
        let transient = Self.filteredTransientItems(
            allItems.filter { $0.local != nil || $0.live == true },
            against: committed
        )
        let visible = (visibleCommitted + transient).sorted { $0.ord < $1.ord }
        let hasOlder = (detail?.hasOlder ?? false) || (committed.count > visibleCommitted.count)
        let (statusText, errorText) = computedStatus()
        let title = self.title
        let working = detail?.state.working ?? false
        let question = detail?.state.question
        let readOnly = detail?.state.canSend == false
        let readOnlyText = detail?.state.offline == true ? "Machine offline"
            : detail?.state.subagent == true ? "Subagent of \(detail?.state.swarm.flatMap { model.summary($0)?.title } ?? "another agent")"
            : "Read only: from the Antigravity app"
        let models = (detail?.state.models?.isEmpty == false ? detail?.state.models : nil) ?? model.meta?.models ?? []
        let currentModel = resolvedModel(in: models)
        let members = swarm?.members ?? []
        let memberStates = Dictionary(members.map { ($0.id, model.agentState($0)) }, uniquingKeysWith: { a, _ in a })
        let memberLooks = swarm.map { model.looks(of: $0) } ?? [:]
        let artifacts = model.artifacts(for: sessionID)

        let snapshot = SessionSnapshot(
            title: title,
            state: statusText,
            working: working,
            question: question,
            error: errorText,
            readOnly: readOnly,
            readOnlyText: readOnlyText,
            model: currentModel,
            models: models,
            target: target,
            members: members,
            memberStates: memberStates,
            memberLooks: memberLooks,
            artifacts: artifacts,
            progress: model.progress(for: sessionID),
            hasOlder: hasOlder,
            refreshing: model.isRefreshing(sessionID),
            connection: connection ?? "",
            look: look,
            lookState: headerState
        )

        let hasDetail = detail != nil
        let firstID = visibleCommitted.first?.id
        let snapVersion = model.detailSnapshotVersion[sessionID] ?? 0
        let refreshedSnapshot = lastSessionID == sessionID && lastHadDetail && hasDetail
            && snapVersion != lastDetailSnapshotVersion
        let prependedOlder = lastSessionID == sessionID && lastHadDetail && hasDetail
            && lastFirstItemID != nil && firstID != nil && firstID != lastFirstItemID
            // Only committed items added above the old first one; transient local/live sends never
            // shift the committed window and never trigger a full setSession resync.
            && visibleCommitted.contains { $0.id == lastFirstItemID }
        let needsFull = forceFull
            || !host.isReady
            || lastSessionID != sessionID
            || prependedOlder
            || refreshedSnapshot
            || (!lastHadDetail && hasDetail)

        if needsFull {
            let isWorker = (summary?.isWorker ?? false) || member != nil
            let placeholder = target.map { _ in "Message" } ?? (isWorker && !title.isEmpty ? "Message \(title)" : "Reply")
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
                readOnlyText: readOnlyText,
                isWorker: isWorker,
                model: currentModel,
                models: models,
                engine: Self.engine(of: currentModel, claudeModels: model.meta?.claudeModels ?? []),
                folder: Self.folderLabel(summary?.cwd),
                target: target,
                items: visible,
                members: members,
                memberStates: memberStates,
                memberLooks: memberLooks,
                artifacts: artifacts,
                progress: snapshot.progress,
                hasOlder: hasOlder,
                refreshing: snapshot.refreshing,
                connection: snapshot.connection,
                draft: model.drafts[sessionID] ?? "",
                look: ChatWebHost.serializeLook(snapshot.look, state: snapshot.lookState)
            )
            lastSessionID = sessionID
            lastHadDetail = hasDetail
            lastDetailSnapshotVersion = snapVersion
            lastFirstItemID = firstID
            lastItems = Dictionary(visible.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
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
            if prev.readOnlyText != snapshot.readOnlyText { fields["readOnlyText"] = snapshot.readOnlyText }
            if prev.model != snapshot.model { fields["model"] = snapshot.model ?? "" }
            if prev.models != snapshot.models {
                fields["models"] = snapshot.models.map { ["id": $0.id, "name": $0.label] }
            }
            if prev.target != snapshot.target {
                fields["target"] = snapshot.target.map { ChatWebHost.serializeTarget($0, look: snapshot.memberLooks[$0.name] ?? Looks.member($0)) } ?? NSNull()
            }
            if prev.members != snapshot.members || prev.memberStates != snapshot.memberStates || prev.memberLooks != snapshot.memberLooks {
                let states = snapshot.memberStates
                fields["members"] = ChatWebHost.serializeMembers(snapshot.members, looks: snapshot.memberLooks) { states[$0.id] ?? .idle }
            }
            if prev.artifacts != snapshot.artifacts {
                fields["artifacts"] = ChatWebHost.serializeArtifacts(snapshot.artifacts)
            }
            if prev.progress != snapshot.progress { fields["progress"] = snapshot.progress?.json ?? NSNull() }
            if prev.hasOlder != snapshot.hasOlder { fields["hasOlder"] = snapshot.hasOlder }
            if prev.refreshing != snapshot.refreshing { fields["refreshing"] = snapshot.refreshing }
            if prev.connection != snapshot.connection { fields["connection"] = snapshot.connection }
            if prev.look != snapshot.look || prev.lookState != snapshot.lookState {
                fields["look"] = ChatWebHost.serializeLook(snapshot.look, state: snapshot.lookState)
            }
        }

        let currentByID = Dictionary(visible.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let upsert = visible.filter { lastItems[$0.id] != $0 }
        let remove = lastItems.keys.filter { currentByID[$0] == nil }

        if !fields.isEmpty || !upsert.isEmpty || !remove.isEmpty {
            host.enqueuePatch(sessionId: sessionID, fields: fields, upsert: upsert, remove: remove)
            lastItems = currentByID
            lastSnapshot = snapshot
            lastFirstItemID = firstID
        }
    }

    // MARK: JS -> Swift action handling

    private func handleWebAction(_ action: WebAction) {
        NotificationManager.shared.recordInteraction()
        switch action {
        case .send(let rawText, let mode, let targetId, let incoming):
            let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            let files = incoming.compactMap { $0.resolve() }
            guard !text.isEmpty || !files.isEmpty else { return }
            // The member is the "@name " tag the draft starts with; deleting the tag sends here.
            let to = targetId ?? sessionID
            target = nil
            model.drafts[sessionID] = ""
            // Enter = steer (invert: false), Cmd+Enter = queue (invert: true).
            let invert = (mode == "queue")
            Task { await model.send(to, text: text, attachments: files, invert: invert) }

        case .createSession:
            break

        case .stop:
            // The page already shows Stopping; a stop the runner never got turns that into a failure.
            Task { if !(await model.cancel(sessionID)) { host.sendCommand("stopFailed") } }

        case .retry(let itemId):
            Task { await model.retry(itemId) }

        case .discard(let itemId):
            model.discard(itemId)
            // A new conversation that was never made: back to Home with the text in the composer.
            if AppModel.isPendingNew(sessionID), model.details[sessionID] == nil, !inPane { nav.home() }

        case .loadOlder:
            shown += 80
            model.shownItems[sessionID] = shown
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

        case .answer(let questionId, let payload):
            Task { await model.answer(questionId, payload: payload, in: sessionID) }

        case .openStep(let itemId):
            if let item = detail?.items.first(where: { $0.id == itemId }) {
#if targetEnvironment(macCatalyst)
                // Resign global first responder so Esc reaches the modal rather than either pane's composer.
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                withAnimation(Motion.quick) { nav.step = StepRef(item: item, sessionID: sessionID) }
#else
                selectedStep = item
#endif
            }

        case .openReasoning(let fromId):
#if targetEnvironment(macCatalyst)
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            withAnimation(Motion.quick) { nav.step = StepRef(turnFrom: fromId, sessionID: sessionID) }
#else
            reasoningFrom = ReasoningTurn(id: fromId)
#endif

        case .openBoardMessage(let message):
#if targetEnvironment(macCatalyst)
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            withAnimation(Motion.quick) { nav.step = StepRef(board: message, sessionID: sessionID) }
#else
            selectedBoard = message
#endif

        case .openMember(let sid):
            guard !sid.isEmpty, sid != sessionID else { return }
            nav.openMember(sid)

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

        case .showMarkdown(let text):
            markdown = MarkdownSource(text: text)

        case .retryLoad:
            model.failed[sessionID] = nil
            Task {
                if !model.connected { model.restart() }
                await model.load(sessionID, force: true)
            }

        case .openLink(let url):
            nav.openWeb(url, in: nav.active ?? sessionID)

        case .openArtifact(let sid, let relPath, _):
            let targetSession = (sid?.isEmpty == false ? sid! : sessionID)
            nav.openArtifact(relPath, in: targetSession)

        case .openSwarmPane(let target, let seq, let channel):
            switch target {
            case "reel":
                nav.openReel()
            case "overview":
                if nav.split {
                    nav.pane = .members
                    nav.showPane = true
                } else {
                    dismissKeyboard()
                    nav.pane = .members
                    withAnimation(Nav.slide) { nav.drawer = .swarm }
                }
            default:
                nav.openBoard(seq: seq, channel: channel)
            }

        case .openReel(let frameId, let seq):
            let resolvedID: String? = {
                if let frameId, !frameId.isEmpty { return frameId }
                if let seq, let hit = swarm?.frames?.first(where: { $0.seq == seq }) { return hit.id }
                return nil
            }()
            nav.openReel(frameID: resolvedID)

        case .openFileLink(let path, let lineStart, let lineEnd, _):
            if let range = path.range(of: "/brain/") {
                let tail = String(path[range.upperBound...])
                let parts = tail.split(separator: "/", maxSplits: 1).map(String.init)
                if parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty {
                    nav.openArtifact(parts[1], in: parts[0])
                    return
                }
            }
            nav.openFile(FileRef(path: path, lineStart: lineStart, lineEnd: lineEnd), in: nav.active ?? sessionID)

        case .mapSelect:
            break
        }
    }

    // MARK: Native pickers -> staged draft attachments

    private func stagePhotos(_ items: [PhotosPickerItem]) async {
        let targetSession = sessionID
        let attachments = await ImagePrep.photos(items)
        guard sessionID == targetSession else { return }
        host.stage(attachments)
    }

    private func stageFiles(_ urls: [URL]) async {
        let targetSession = sessionID
        let attachments = await ImagePrep.files(urls)
        guard sessionID == targetSession else { return }
        host.stage(attachments)
    }

    // MARK: Toolbar & navigation helpers

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
#if !targetEnvironment(macCatalyst)
        ToolbarItem(placement: .principal) {
            ChatHeader(title: title, id: sessionID)
                .frame(maxWidth: 360)
                .transaction(value: sessionID) { $0.animation = nil }
        }
        .sharedBackgroundVisibility(.hidden)
#endif
        if nav.hasDrawer {
            ToolbarItem(placement: .topBarLeading) {
                Button { nav.toggle() } label: { RoundIcon(symbol: RoundIcon.chats) }
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Chats")
            }
        }
        if !nav.split {
            ToolbarItem(placement: .primaryAction) {
                Button { toggleMembers() } label: {
                    RoundIcon(symbol: PaneSafariBar.sidebarSymbol)
                        .overlay(alignment: .topTrailing) {
                            if let swarm, swarm.members.contains(where: { model.agentState($0).isBusy || model.agentState($0) == .asking }) {
                                Circle().fill(swarm.members.contains { model.agentState($0) == .asking } ? Color.orange : .green)
                                    .frame(width: 8, height: 8)
                                    .offset(x: 4, y: -4)
                            }
                        }
                }
                .buttonBorderShape(.circle)
                .accessibilityLabel("Show Right Pane")
            }
        }
    }

    /// A link that has been down for 3 s, shown as a small pill floating above the composer. The app
    /// keeps retrying until it reconnects, so the pill always says Reconnecting.
    private var connection: String? {
        model.connectionTrouble && model.loadedOnce ? "Reconnecting" : nil
    }

    /// Who ⇧⌘2 can message from here: the swarm's live members other than this chat.
    private var targets: [Member] {
        (swarm?.members ?? []).filter {
            $0.conversation != nil && $0.conversation != sessionID && !$0.isSubagent && !["stopped", "killed"].contains($0.state)
        }
    }

    private func handle(_ command: ChatCommand) {
        switch command {
        case .members: toggleMembers()
        case .details: showInfo.toggle()
        case .focus: host.sendCommand("focus")
        case .attach: showFiles = true
        case .queue: host.sendCommand("submitQueue")
        case .stop: host.sendCommand("stop")  // through the page, which shows it at once
        case .messageMember: if !targets.isEmpty { picking = true }
        }
    }
}
