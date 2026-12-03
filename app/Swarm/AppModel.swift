import Foundation
import Observation
import UIKit

/// Everything the app shows, kept current from the runner's event stream.
@MainActor
@Observable
final class AppModel {
    /// The settings sheet on iPhone and iPad (the Mac opens its Settings window instead).
    var showSettings = false
    /// The bug report being written (`BugReport`), shown as a sheet over the window.
    var bugDraft: BugDraft?
    /// Local optimistic read watermarks so unread dots vanish instantly before the `/read` round-trip.
    private var optimisticReadAt: [String: Double] = [:]
    @ObservationIgnored private var lastReadPostedAt: [String: Date] = [:]

    /// Workers pinned under their coordinator in the chat list, by coordinator (swarm) id, in pin
    /// order. the runner keeps them (`pinned_workers` on the coordinator's row), so the iPhone, iPad
    /// and Mac show the same pins.
    typealias PinnedWorker = Swarm.PinnedWorker
    private(set) var pinnedWorkers: [String: [PinnedWorker]] = [:]

    /// The `pinned` value to send: the time when pinning (it orders the pinned rows), false to unpin.
    static func pinValue(_ on: Bool, at: Double? = nil) -> Any {
        on ? (at.flatMap { $0 > 0 ? $0 : nil } ?? Date().timeIntervalSince1970) : false
    }

    func isPinnedWorker(_ id: String, in swarmID: String) -> Bool {
        pinnedWorkers[swarmID]?.contains { $0.id == id } == true
    }

    /// Conversations whose archive was requested while they were in a turn: they stay active until
    /// their turn ends naturally, then move to Archived on the server.
    var pendingArchive: Set<String> = []

    func isInTurn(_ id: String) -> Bool {
        if details[id]?.state.working == true { return true }
        if let st = agentState(id), st == .working || st == .speaking { return true }
        return sessions.first(where: { $0.id == id })?.working == true
    }

    func togglePinnedWorker(_ id: String, name: String, in swarmID: String) {
        let pinning = !isPinnedWorker(id, in: swarmID)
        if pinning {
            if pendingArchive.contains(id) { return }
            if let m = member(for: id)?.member, ["stopped", "killed"].contains(m.state) { return }
        }
        if let i = sessions.firstIndex(where: { $0.id == swarmID }) {
            var list = sessions[i].pinnedWorkers ?? []
            if pinning { list.append(PinnedWorker(id: id, name: name)) } else { list.removeAll { $0.id == id } }
            sessions[i].pinnedWorkers = list
        }
        let value: Any = pinning ? Date().timeIntervalSince1970 : false
        Task { await organize(id, ["pinned": value]) }
    }

    // MARK: Marks

    /// The mark each member conversation last showed, kept on the device so a worker draws the same
    /// mark at launch, before its lead's swarm has loaded (the chat list's pinned rows, the `@` menu).
    @ObservationIgnored private var savedLooks: [String: [String]] =
        UserDefaults.standard.dictionary(forKey: "memberLooks") as? [String: [String]]
        ?? UserDefaults.standard.dictionary(forKey: "pinLooks") as? [String: [String]] ?? [:]

    /// An agent's mark by its conversation id. Every native view and every page that draws an agent
    /// gets the mark here (or from `looks(of:)` for a whole swarm) and nowhere else, so one agent has
    /// one mark everywhere: a member's comes from its swarm's layout (`Looks.members`: hand picks,
    /// the runner's colors, shapes kept unique), a top-level conversation's from its own summary.
    /// `design-lint.js` fails on a Swift file outside Icons.swift and AppModel.swift that makes a
    /// mark itself.
    func look(of id: String) -> Look {
        // A lead listed among its own members (the coordinator row) takes its own mark below:
        // `looks(of:)` asks for the lead's, which would come back here forever.
        if let (sw, m) = member(for: id), sw.id != id { return looks(of: sw)[m.name] ?? Looks.member(m) }
        if let saved = savedLooks[id], saved.count == 3 { return Look(shape: saved[0], face: saved[1], hex: saved[2]) }
        if let s = summary(id) { return Looks.session(s) }
        return Look(hex: IconPalette.auto[IconPalette.start(id)])
    }

    /// Whether a worker's mark is remembered from its swarm (`memberLooks`).
    func hasSavedLook(_ id: String) -> Bool { savedLooks[id]?.count == 3 }

    /// Every member's mark in a swarm, by member name; `coordinator` is the lead's own.
    func looks(of sw: SwarmDetail) -> [String: Look] {
        let lead = look(of: sw.id)
        var out = Looks.members(sw.members, coordinator: lead)
        out["coordinator"] = lead
        return out
    }

    // MARK: Agent references

    /// The one resolver from an @id, a board id, a conversation id or a display name to the agent,
    /// for every native surface that shows an agent named in text (previews, tool rows, subtitles).
    /// The page asks the same through `/v1/agent-labels` (`Mentions.labels`). Unknown (an agent deleted
    /// since): `known` false, a gray mark and the id itself.
    func agentRef(_ token: String) -> AgentRef {
        let id = token.hasPrefix("@") ? String(token.dropFirst()) : token
        var conv: String?
        var board = id
        if let name = boardIDs[id] { conv = id; board = name }
        else if let c = boardIDs.first(where: { $0.value == id })?.key { conv = c }
        else if let a = boardLabels.first(where: { $0.value.label == id }) { board = a.key; conv = a.value.session }
        if conv == nil, let s = boardLabels[board]?.session { conv = s }
        let label = conv.flatMap { member(for: $0)?.member.label } ?? boardLabels[board]?.label
            ?? conv.flatMap { summary($0) }.map { plain($0.title) }.flatMap { $0.isEmpty ? nil : $0 }
        guard let conv else {
            if let label { return AgentRef(id: board, name: label, conversation: nil, look: Look(hex: "#8E8E93"), known: true) }
            return AgentRef(id: id, name: id, conversation: nil, look: Look(hex: "#8E8E93"), known: false)
        }
        return AgentRef(id: board, name: label ?? board, conversation: conv, look: look(of: conv), known: true)
    }

    /// An @id, bare or alone in backticks (agents write `@id`); the backticks go with it.
    private static let agentIDPattern = try! NSRegularExpression(pattern: #"(?<![\w@./&#-])(`?)@([A-Za-z][\w-]*[A-Za-z0-9])\1"#)

    /// `text` split around the @ids of agents the app knows (`all`: every @id, as where the text is
    /// known to name agents, a board tool's target).
    func agentRuns(_ text: String, all: Bool = false) -> [(text: String, agent: AgentRef?)] {
        let ns = text as NSString
        var out: [(String, AgentRef?)] = []
        var last = 0
        for m in Self.agentIDPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let ref = agentRef(ns.substring(with: m.range(at: 2)))
            guard ref.known || all else { continue }
            if m.range.location > last { out.append((ns.substring(with: NSRange(location: last, length: m.range.location - last)), nil)) }
            out.append(("", ref))
            last = m.range.location + m.range.length
        }
        if last < ns.length { out.append((ns.substring(from: last), nil)) }
        return out
    }

    /// `text` with every agent's @id as its name, for a surface that only takes a string (a menu or
    /// command-center subtitle, a notification).
    func agentNames(_ text: String, all: Bool = false) -> String {
        agentRuns(text, all: all).map { $0.agent?.name ?? $0.text }.joined()
    }

    /// The board's agents by id (name, display name, conversation), kept by `Mentions` when it loads
    /// the board; written only when changed.
    func setBoardLabels(_ rows: [String: BoardLabel]) {
        if boardLabels != rows { boardLabels = rows }
    }

    private func rememberLooks(_ coord: String) {
        guard let sw = swarms.peek(coord), !sw.members.isEmpty else { return }
        let looks = looks(of: sw)
        var changed = false
        for m in sw.members {
            guard let conv = m.conversation, let look = looks[m.name] else { continue }
            let saved = [look.shape, look.face, look.hex]
            if savedLooks[conv] != saved { savedLooks[conv] = saved; changed = true }
        }
        if changed { UserDefaults.standard.set(savedLooks, forKey: "memberLooks") }
    }

    /// Single source of truth shared by `ThreadsView` unread blue dots and the app icon badge.
    /// Workers are never shown as top-level sidebar rows and never contribute to unread state.
    func isUnread(_ s: SessionSummary) -> Bool {
        guard !s.isWorker else { return false }
        return (s.unreadAt ?? 0) > max(s.readAt ?? 0, optimisticReadAt[s.id] ?? 0)
    }

    /// A pinned worker's own dot, on its row only; it never counts toward the badge.
    func isUnread(_ pin: PinnedWorker) -> Bool {
        (pin.unreadAt ?? 0) > max(pin.readAt ?? 0, optimisticReadAt[pin.id] ?? 0)
    }

    var topLevelUnreadCount: Int {
        sessions.reduce(0) { $0 + (isUnread($1) ? 1 : 0) }
    }

    func syncBadge(force: Bool = false) {
        guard loadedOnce else { return }
        NotificationManager.shared.updateBadge(topLevelUnreadCount, force: force)
    }

    func markRead(_ id: String, force: Bool = false) {
        guard !id.isEmpty, !Self.isPendingNew(id) else { return }
        let idx = sessions.firstIndex(where: { $0.id == id })
        let existing = idx.map { sessions[$0] } ?? details[id]?.state.summary
        let pin = pinnedWorkers.values.lazy.flatMap { $0 }.first { $0.id == id }
        let wasUnread = existing.map { isUnread($0) } ?? false || pin.map { isUnread($0) } ?? false
        guard force || wasUnread else { return }

        let now = Date().timeIntervalSince1970
        let markTime = max(now, existing?.unreadAt ?? 0, existing?.effectiveSortAt ?? 0, pin?.unreadAt ?? 0)
        optimisticReadAt[id] = max(optimisticReadAt[id] ?? 0, markTime)

        if let idx {
            sessions[idx].readAt = max(sessions[idx].readAt ?? 0, markTime)
        }
        // Read before writing: `details[id]?.x = f(details[id])` starts the @Observable modify
        // access before evaluating the right side, a fatal exclusivity conflict (build 83 crash on send).
        if let detail = details[id] {
            details[id]?.state.readAt = max(detail.state.readAt ?? 0, markTime)
        }

        syncBadge(force: true)
        NotificationManager.shared.clearDelivered(sessionID: id)

        let lastPosted = lastReadPostedAt[id] ?? .distantPast
        if force || wasUnread || Date().timeIntervalSince(lastPosted) >= 1.0 {
            lastReadPostedAt[id] = Date()
            let deviceID = NotificationManager.deviceID
            let api = self.api
            Task {
                try? await api.markRead(id, deviceID: deviceID)
            }
        }
    }

    private func sortSessions(_ list: [SessionSummary]) -> [SessionSummary] {
        list.sorted { a, b in
            if a.isPinned != b.isPinned { return a.isPinned }
            if a.isPinned {
                // Pinned chats keep the order they were pinned in; activity only reorders the rest.
                let pa = a.pinnedAt ?? 0, pb = b.pinnedAt ?? 0
                return pa != pb ? pa < pb : a.id < b.id
            }
            let ta = a.effectiveSortAt
            let tb = b.effectiveSortAt
            if ta != tb { return ta > tb }
            return a.id < b.id
        }
    }

    private func applyingOptimisticRead(_ s: SessionSummary) -> SessionSummary {
        var copy = s
        if let local = optimisticReadAt[s.id] {
            if let serverRead = copy.readAt, serverRead >= local {
                optimisticReadAt.removeValue(forKey: s.id)
            } else {
                copy.readAt = max(copy.readAt ?? 0, local)
            }
        }
        return copy
    }
    var sessions: [SessionSummary] = [] {
        didSet { indexSessions(was: oldValue) }
    }
    /// The chat list's rows by id, observed per row (`Keyed`): `summary(_:)` is read by every chat
    /// view, header and pane, and none of them should wake when another chat's row changes.
    private let listed = Keyed<SessionSummary>()
    /// What `summary(_:)` answers, by id: kept apart from `details` so that a view showing a chat's
    /// title or icon is not woken by every item streamed into its transcript.
    private let summaries = Keyed<SessionSummary>()

    private func refreshSummary(_ id: String) {
        let row = listed.peek(id)
        guard var s = details.peek(id)?.state.summary else {
            summaries[id] = row
            return
        }
        if let t = row?.title, !t.isEmpty { s.title = t }
        summaries[id] = s
    }

    /// What is derived from `sessions`, each written only when it changed.
    private func indexSessions(was: [SessionSummary]) {
        let now = Set(sessions.map(\.id))
        for old in was where !now.contains(old.id) { listed[old.id] = nil }
        var pins: [String: [PinnedWorker]] = [:]
        for s in sessions {
            listed[s.id] = s
            if let list = s.pinnedWorkers, !list.isEmpty { pins[s.id] = list }
        }
        if pins != pinnedWorkers { pinnedWorkers = pins }
    }
    /// Archived conversations, newest first, for the chat list's collapsed Archived section.
    var archived: [SessionSummary] = []
    var sections: [String] = []
    /// Board id of each conversation that is an agent on the board, by conversation id: what agents
    /// address it by, so what Copy ID copies.
    var boardIDs: [String: String] = [:]
    /// Every board agent's display name and conversation by board id (`Mentions`), for `agentRef`.
    var boardLabels: [String: BoardLabel] = [:]
    /// Every loaded chat, by id. A view observes the chats it reads, not the others (`Keyed`).
    let details = Keyed<SessionDetail>()
    /// Incremented whenever `load(id, force: true)` replaces an already-loaded session detail so
    /// `ChatView` reconciles via a non-animated full snapshot instead of a mass animated patch.
    var detailSnapshotVersion: [String: Int] = [:]
    /// How many items of each chat its view shows, once it has shown more than the first 80 (older
    /// pages loaded by scrolling up or by the page filling a short transcript). Coming back to the
    /// chat shows that many at once; starting from 80 again made the page ask for the older pages one
    /// by one on every switch, a whole redraw each.
    @ObservationIgnored var shownItems: [String: Int] = [:]
    /// Every loaded swarm, by its coordinator's id, observed per swarm like `details`.
    let swarms = Keyed<SwarmDetail>()
    /// The swarm each member conversation belongs to (its coordinator's id), kept with `swarms`:
    /// `member(for:)` is asked by every row of the chat list and must not read every swarm.
    private let swarmOfMember = Keyed<String>()
    @ObservationIgnored private var membersIndexed: [String: Set<String>] = [:]

    private func swarmChanged(_ coord: String) {
        let now = Set((swarms.peek(coord)?.members ?? []).compactMap(\.conversation))
        for gone in (membersIndexed[coord] ?? []).subtracting(now) where swarmOfMember.peek(gone) == coord {
            swarmOfMember[gone] = nil
        }
        for id in now { swarmOfMember[id] = coord }
        membersIndexed[coord] = now
        rememberLooks(coord)
    }
    /// What every conversation's own runner last said it is doing: the single source of each agent's
    /// mark, read through `agentState(_:)`.
    /// Not observed itself: every report moves a stream position in it, and observing that woke
    /// every view that draws an agent on every event. `agentStatesVersion` is what views observe,
    /// and it moves only when some agent's state changed.
    @ObservationIgnored private var agentStates = AgentStates()
    private var agentStatesVersion = 0
    private func report(_ s: SessionSummary, seq: Int?) {
        if agentStates.report(s, seq: seq) { agentStatesVersion += 1 }
    }
    var artifactsBySession: [String: [ArtifactSummary]] = [:]
    /// What each conversation's agent reports with the board's `progress` tool.
    var progressBySession: [String: WorkProgress] = [:]
    var meta: Meta?
    var connected = false { didSet { if connected != oldValue { updateConnectionTrouble() } } }
    var reconnecting = false { didSet { if reconnecting != oldValue { updateConnectionTrouble() } } }
    var lastError: String?
    var loadedOnce = false
    /// True once the link has stayed down for `troubleDelay` seconds straight: the Reconnecting/Offline
    /// pill and the Home error wait for it, so a reconnect that lands quickly (every return from the
    /// background) shows nothing.
    private(set) var connectionTrouble = false
    @ObservationIgnored private var troubleTask: Task<Void, Never>?
    private static let troubleDelay: Duration = .seconds(3)
    private var linkDown: Bool { reconnecting || !connected }

    private func updateConnectionTrouble() {
        guard linkDown else {
            troubleTask?.cancel()
            troubleTask = nil
            if connectionTrouble { connectionTrouble = false }
            return
        }
        guard !connectionTrouble, troubleTask == nil else { return }
        troubleTask = Task { [weak self] in
            try? await Task.sleep(for: Self.troubleDelay)
            guard let self, !Task.isCancelled else { return }
            self.troubleTask = nil
            if self.linkDown { self.connectionTrouble = true }
        }
    }
    /// Unsent composer text keyed by session id (empty string for Home).
    var drafts: [String: String] = [:]
    /// Bumped whenever a failed background notification reply injects a draft.
    var draftRevision = 0
    /// Currently visible conversation ids (main column + right member pane); ref-counted across transitions.
    @ObservationIgnored private var visibleCounts: [String: Int] = [:]
    var visibleSessionIDs: Set<String> { Set(visibleCounts.keys) }

    func retainVisible(_ id: String) {
        visibleCounts[id, default: 0] += 1
        touchDetail(id)
        if NotificationManager.shared.isAppActive {
            markRead(id)
        }
    }

    func releaseVisible(_ id: String) {
        guard let n = visibleCounts[id] else { return }
        if n <= 1 { visibleCounts.removeValue(forKey: id) } else { visibleCounts[id] = n - 1 }
    }

    /// Pulls any unsent text saved by a failed lock-screen / background notification Reply into `drafts`.
    func consumePendingNotificationDrafts() {
        let d = UserDefaults.standard
        guard let saved = d.dictionary(forKey: NotificationConstants.pendingDraftsKey) as? [String: String],
              !saved.isEmpty else { return }
        var changed = false
        for (sid, text) in saved where !text.isEmpty {
            let current = drafts[sid]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if current.isEmpty {
                drafts[sid] = text
            } else if current != text {
                drafts[sid] = current + "\n" + text
            }
            changed = true
        }
        d.removeObject(forKey: NotificationConstants.pendingDraftsKey)
        if changed { draftRevision += 1 }
    }

    /// A model picked in the new-conversation composer, for the next conversation only.
    /// Nil means the runner's Default Model from Settings.
    var newModel: String?
    var newFolder: String? {
        didSet { UserDefaults.standard.set(newFolder, forKey: "newFolder") }
    }
    /// The new-conversation composer's mode: "chat" or "claude" (a Claude Code conversation).
    var newMode: String {
        didSet {
            UserDefaults.standard.set(newMode, forKey: "newMode")
            if newMode != oldValue { newModel = nil }
        }
    }
    /// Models and default for the composer's current mode: Claude Code has its own.
    var newModels: [ModelInfo] { newMode == "claude" ? (meta?.claudeModels ?? []) : (meta?.models ?? []) }
    var newDefaultModel: String? { newMode == "claude" ? meta?.claudeModel : meta?.model }

    var base: String {
        didSet {
            UserDefaults.standard.set(base, forKey: "base")
            restart()
        }
    }
    var token: String {
        didSet {
            UserDefaults.standard.set(token, forKey: "token")
            restart()
        }
    }

    private var boot = ""
    private var seq = 0
    private var loop: Task<Void, Never>?
    private var loading: [String: Task<Void, Never>] = [:]
    private var loadGeneration: [String: Int] = [:]
    private var loadingOlder = Set<String>()
    private var loadingSwarm = Set<String>()
    /// Cached sessions invalidated by a reconnect/reset; refreshed lazily when opened.
    private var stale = Set<String>()
    /// Cached swarms invalidated by a reconnect/reset; refreshed when visible or opened.
    private var staleSwarms = Set<String>()
    /// SSE item updates received while an HTTP `load(id)` is in flight, replayed if `event.seq > response.seq`.
    @ObservationIgnored private var pendingSSEDuringLoad: [String: [(seq: Int, upsert: [Item], remove: [String])]] = [:]
    /// Most-recently-used order for cached `details` to bound memory footprint.
    @ObservationIgnored private var detailAccessOrder: [String] = []
    /// Every chat the user switches between stays loaded: one is about 80 slim items, so 150 cost a few
    /// MB. With 24, walking the list evicted the chats further down and each one fetched again.
    @ObservationIgnored private let maxCachedDetails = 150
    /// How far down the list `warmDetails` loads ahead, and how many of those it refreshes after a reconnect.
    @ObservationIgnored private let warmCount = 40
    @ObservationIgnored private let warmStaleCount = 12
    @ObservationIgnored private nonisolated(unsafe) var memoryWarningObserver: NSObjectProtocol?
    @ObservationIgnored private nonisolated(unsafe) var prefsObserver: NSObjectProtocol?
    private var localSeq = 0
    private var unsent: [String: (String, String, [Attachment], Bool)] = [:]
    /// When a message went out, per conversation, until the first reply step arrives.
    @ObservationIgnored private var awaitingReply: [String: Date] = [:]
    /// Items the event stream has removed ("session/id"). A send's HTTP reply can arrive after the
    /// stream already delivered and removed the runner's copy of the message (it was saved meanwhile);
    /// upserting the reply then would bring back a stale "Sent" duplicate below the answer.
    @ObservationIgnored private var removedItems = Set<String>()
    /// Conversations whose last fetch failed, with the reason.
    var failed: [String: String] = [:]

    var api: API {
        #if DEBUG
        if let deadBase { return API(base: deadBase, token: token) }
        #endif
        return API(base: base, token: token)
    }
    #if DEBUG
    /// Debug launch argument `-dropAfter <seconds>`: that long after the first load the client
    /// switches to a dead port and reconnects, to check the connection pill in the simulator.
    @ObservationIgnored private var deadBase: String?
    #endif

    init() {
        Task.detached(priority: .background) { ChatMediaCache.trimDisk() }
        let d = UserDefaults.standard
        base = API.configuredBase
        token = API.configuredToken
        newFolder = d.string(forKey: "newFolder")
        newMode = d.string(forKey: "newMode") == "claude" ? "claude" : "chat"
        swarms.onChange = { [weak self] coord in self?.swarmChanged(coord) }
        Looks.sessionLook = { [weak self] id in self?.summary(id).map(Looks.session) }
        details.onChange = { [weak self] id in self?.refreshSummary(id) }
        listed.onChange = { [weak self] id in self?.refreshSummary(id) }
        prefsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pushSharedPrefs() }
        }
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMemoryWarning() }
        }
    }

    deinit {
        if let prefsObserver { NotificationCenter.default.removeObserver(prefsObserver) }
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    private func handleMemoryWarning() {
        MarkdownText.clearCaches()
        evictDetails(keepLimit: 4)
    }

    private func touchDetail(_ id: String) {
        detailAccessOrder.removeAll { $0 == id }
        detailAccessOrder.append(id)
    }

    private func evictDetails(keepLimit: Int? = nil) {
        let limit = keepLimit ?? maxCachedDetails
        guard details.count > limit else { return }
        let protected = visibleSessionIDs.union(unsent.values.map(\.0))
        var kept: [String] = []
        var remaining = details.count
        for id in detailAccessOrder {
            if remaining > limit, !protected.contains(id), details.peek(id) != nil {
                details[id] = nil
                stale.remove(id)
                shownItems[id] = nil
                remaining -= 1
            } else {
                kept.append(id)
            }
        }
        detailAccessOrder = kept
    }

    // MARK: Connection

    func start() {
        Telemetry.shared.api = { [weak self] in self?.api ?? API(base: API.defaultBase, token: API.defaultToken) }
        guard loop == nil else { return }
        updateConnectionTrouble()
        CrashReport.sendPending(api)
        loop = Task { [weak self] in await self?.run() }
    }

    /// Silently stops the SSE loop while iOS suspends the app in the background so the
    /// inevitable socket drop does not surface as a false disconnect error or telemetry noise.
    func pauseForBackground() {
        loop?.cancel()
        loop = nil
    }

    func restart() {
        loop?.cancel()
        loop = nil
        boot = ""
        if loadedOnce {
            reconnecting = true
            lastError = nil
        }
        start()
    }

    private func run() async {
        var delay: Double = 1
        var needBootstrap = true
        while !Task.isCancelled {
            do {
                if needBootstrap {
                    if loadedOnce && lastError == nil { reconnecting = true }
                    try await refreshList()
                    if let m = try? await api.meta() {
                        meta = m
                    }
                    await refreshActiveAfterReconnect()
                    Task(priority: .utility) { [weak self] in await self?.warmDetails() }
                    needBootstrap = false
                }
                connected = true
                reconnecting = false
                lastError = nil
                delay = 1
                let streamStart = Date()
                var receivedAny = false
                for try await event in api.events(since: seq, boot: boot) {
                    if Task.isCancelled { return }
                    receivedAny = true
                    apply(event)
                }
                // Normal SSE EOF (e.g. the runner 600s rotation): seamlessly resume from old `seq` with
                // zero delay, without marking sessions stale or skipping events.
                if Date().timeIntervalSince(streamStart) >= 5 || receivedAny {
                    continue
                }
                // Immediate empty EOF from a proxy drop: fall through to reconnect with backoff.
                needBootstrap = true
                connected = false
                reconnecting = loadedOnce && delay == 1
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                let firstDrop = connected || (loadedOnce && lastError == nil)
                needBootstrap = true
                connected = false
                reconnecting = firstDrop
                lastError = error.localizedDescription
                Telemetry.log("disconnect", ["error": error.localizedDescription, "retry_in": delay])
            }
            try? await Task.sleep(for: .seconds(delay))
            delay = min(delay * 2, 15)
        }
    }

    /// Whether opening `id` would show a cached transcript that a fetch is about to replace: the chat
    /// view holds the transcript back until it lands (briefly), so a switch shows one state, not two.
    func isRefreshing(_ id: String) -> Bool {
        details[id] != nil && (stale.contains(id) || loading[id] != nil)
    }

    /// Loads the chats he is likely to open next in the background, so opening one shows its
    /// transcript at once. Without it most opens waited for the runner first (Mac telemetry
    /// 2026-12-01: 77 % of opens uncached, 0.3 s median, 0.6 s at p90, a blank transcript meanwhile).
    /// The list's top level is a handful of leads; most opens are their workers, so the order is the
    /// leads, their pinned workers, then their other workers by last activity (subagents left out).
    /// The stream keeps every loaded chat current, so only chats never loaded are fetched, and after a
    /// reconnect the first few that went stale; three at a time.
    private func warmDetails() async {
        let leads = sessions.prefix(10).map(\.id)
        for lead in leads where swarms.peek(lead) == nil {
            await ensureSwarm(lead)
        }
        var order: [String] = []
        var seen = Set<String>()
        func add(_ id: String?) {
            guard let id, !id.isEmpty, seen.insert(id).inserted else { return }
            order.append(id)
        }
        sessions.forEach { add($0.id) }
        for lead in leads { (pinnedWorkers[lead] ?? []).forEach { add($0.id) } }
        let workers = leads.flatMap { swarms.peek($0)?.members ?? [] }
            .filter { $0.kind != "subagent" }
            .sorted { ($0.updated ?? 0) > ($1.updated ?? 0) }
        workers.forEach { add($0.conversation) }
        let ids = order.prefix(warmCount).enumerated().compactMap { i, id -> String? in
            if loading[id] != nil { return nil }
            if details.peek(id) == nil { return id }
            return i < warmStaleCount && stale.contains(id) ? id : nil
        }
        guard !ids.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            var queue = ids.makeIterator()
            for _ in 0..<3 {
                guard let id = queue.next() else { break }
                group.addTask { await self.load(id, force: self.details.peek(id) != nil, warm: true) }
            }
            while await group.next() != nil {
                if Task.isCancelled { return }
                guard let id = queue.next() else { continue }
                group.addTask { await self.load(id, force: self.details.peek(id) != nil, warm: true) }
            }
        }
    }

    /// Marks off-screen cached sessions and swarms stale, and refreshes all currently visible sessions + their swarms.
    private func refreshActiveAfterReconnect() async {
        stale.formUnion(details.keys)
        staleSwarms.formUnion(swarms.keys)
        // Every return from the background reconnects. Refresh the chats opened most recently in the
        // background too, so switching to one shows its current transcript at once instead of the
        // cached one followed, a moment later, by the fetched one.
        let recent = detailAccessOrder.reversed().filter { !visibleSessionIDs.contains($0) }.prefix(6)
        Task {
            for id in recent where stale.contains(id) && loading[id] == nil {
                await load(id, force: true)
            }
        }
        // Every other swarm held here (a pinned worker's lead in the chat list, a page's members) missed the
        // same events: an agent woken from the archive meanwhile would stay drawn archived until its lead
        // was opened (2026-12-02). Fetch them again after the visible ones.
        defer {
            Task(priority: .utility) { [weak self] in
                guard let self else { return }
                for coord in self.staleSwarms where self.swarms.peek(coord) != nil { await self.ensureSwarm(coord) }
            }
        }
        let visible = Array(visibleSessionIDs)
        guard !visible.isEmpty else { return }
        var refreshedSwarms = Set<String>()
        var tasks: [Task<Void, Never>] = []
        for id in visible where details[id] != nil || failed[id] != nil {
            if let coord = coordinatorID(for: id) {
                refreshedSwarms.insert(coord)
            }
            tasks.append(Task { await self.load(id, force: true) })
        }
        for task in tasks {
            await task.value
        }
        for id in visible {
            if let coord = coordinatorID(for: id), staleSwarms.contains(coord), !refreshedSwarms.contains(coord) {
                await ensureSwarm(coord)
            }
        }
    }

    /// The shared settings (Settings > General and Display) live on the runner so every device shares them and
    /// agents can change them; UserDefaults holds the local copy the views read. The runner's value wins; a
    /// setting it has never seen is taken from this device.
    private func syncSharedPrefs(_ remote: [String: PrefValue]) {
        let defaults = UserDefaults.standard
        var missing: [String: Any] = [:]
        for key in Prefs.shared {
            if let value = remote[key] {
                sharedPrefs[key] = value
                if Prefs.value(key, in: defaults) != value { defaults.set(value.any, forKey: key) }
            } else if let local = Prefs.value(key, in: defaults) {
                sharedPrefs[key] = local
                missing[key] = local.any
            }
        }
        sharedPrefsSynced = true
        if !missing.isEmpty {
            let api = api
            Task { try? await api.setPrefs(missing) }
        }
    }

    /// The shared settings as last agreed with the runner, so a change made here (Settings, ⌘K Appearance) goes
    /// up and one that came down does not go back.
    @ObservationIgnored private var sharedPrefs: [String: PrefValue] = [:]
    /// Nothing goes up before the runner's values came down: they may be newer than this device's.
    @ObservationIgnored private var sharedPrefsSynced = false

    private func pushSharedPrefs() {
        guard sharedPrefsSynced else { return }
        var changed: [String: Any] = [:]
        for key in Prefs.shared {
            if let value = Prefs.value(key), sharedPrefs[key] != value {
                sharedPrefs[key] = value
                changed[key] = value.any
            }
        }
        if !changed.isEmpty {
            let api = api
            Task { try? await api.setPrefs(changed) }
        }
    }

    func refreshList() async throws {
        let list = try await api.sessions()
        Perf.begin("refreshList")
        defer { Perf.end("refreshList") }
        // Written only when different: a write wakes every view that reads the list.
        let listed = sortSessions(list.sessions.map(applyingOptimisticRead))
        if sessions != listed { sessions = listed }
        if archived != list.archived ?? [] { archived = list.archived ?? [] }
        if !pendingArchive.isEmpty {
            let archivedIDs = Set(archived.map(\.id))
            pendingArchive.subtract(archivedIDs)
        }
        if boot != list.boot { agentStates.restartStream() }
        for s in list.sessions { report(s, seq: list.seq) }
        if sections != list.sections ?? [] { sections = list.sections ?? [] }
        if let ids = list.agents, boardIDs != ids {
            boardIDs = ids
            Task { await Mentions.refresh(self) }
        }
        // The list is a snapshot at list.seq: the stream picks up from there.
        if boot != list.boot {
            boot = list.boot
            seq = list.seq
        } else {
            seq = max(seq, list.seq)
        }
        #if DEBUG
        let drop = UserDefaults.standard.double(forKey: "dropAfter")
        if !loadedOnce, drop > 0 {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(drop))
                self?.deadBase = "http://127.0.0.1:9"
                self?.restart()
            }
        }
        #endif
        loadedOnce = true
        syncSharedPrefs(list.prefs ?? [:])
        // Pinned workers show their coordinator's member icons and states: load those swarms now,
        // not when the coordinator is first opened.
        for coord in pinnedWorkers.keys where swarms[coord] == nil {
            Task { await self.ensureSwarm(coord) }
        }
        if NotificationManager.shared.isAppActive {
            for id in visibleSessionIDs {
                if let s = sessions.first(where: { $0.id == id }), isUnread(s) {
                    markRead(id)
                }
            }
        }
        syncBadge(force: true)
        NotificationManager.shared.reconcileDelivered(sessions: sessions)
    }

    /// The fetch runs in its own task: a view that disappears mid-request must not cancel it for the next one.
    func load(_ id: String, force: Bool = false, warm: Bool = false) async {
        if Self.isPendingNew(id) { return }
        let coord = coordinatorID(for: id)
        let isStale = stale.contains(id) || (coord.map { staleSwarms.contains($0) } ?? false)
        if !force, details[id] != nil {
            touchDetail(id)
            if isStale, loading[id] == nil {
                Task { await self.load(id, force: true) }
            }
            return
        }
        if !force, let running = loading[id] {
            return await running.value
        }
        if force {
            loading[id]?.cancel()
        }
        let gen = (loadGeneration[id] ?? 0) + 1
        loadGeneration[id] = gen
        pendingSSEDuringLoad[id] = []
        let needSwarm = coord.map { swarms[$0] == nil || staleSwarms.contains($0) } ?? false
        let cached = details[id] != nil
        let existingNonLocal = details[id]?.items.filter { $0.local == nil }.count ?? 0
        let fetchLimit = max(80, min(existingNonLocal, 400))
        let task = Task {
            let started = Date()
            do {
                let r = try await api.detail(id, slim: true, limit: fetchLimit, before: nil, includeSwarm: needSwarm)
                guard loadGeneration[id] == gen else { return }
                Perf.count(cached ? "load.cached" : "load.new")
                Telemetry.log("load", session: id, ms: Date().timeIntervalSince(started) * 1000,
                              ["cached": cached, "items": r.detail.items.count, "swarm": needSwarm, "warm": warm])
                var incoming = r.detail
                // Replay any SSE items newer than this snapshot that arrived while the HTTP request was in flight.
                if let buffered = pendingSSEDuringLoad[id], !buffered.isEmpty {
                    for delta in buffered where delta.seq > r.seq {
                        incoming.apply(upsert: delta.upsert, remove: delta.remove)
                    }
                }
                // Preserve already-loaded older pages and unsent/sending local items across a refresh.
                if let existing = details[id] {
                    if incoming.hasOlder,
                       let firstIncoming = incoming.items.first(where: { $0.local == nil }),
                       let cutIdx = existing.items.firstIndex(where: { $0.id == firstIncoming.id }),
                       cutIdx > 0 {
                        let olderPrefix = existing.items[..<cutIdx].filter { $0.local == nil }
                        if !olderPrefix.isEmpty {
                            incoming.prepend(olderPrefix, hasOlder: existing.hasOlder, oldestId: existing.oldestId)
                        }
                    }
                    let locals = existing.items.filter { $0.local != nil }
                    if !locals.isEmpty {
                        incoming.apply(upsert: locals, remove: [])
                    }
                }
                // A refresh after a reconnect usually brings what the stream already delivered. Only
                // a transcript that really differs is redrawn whole (unanimated); a few changed items
                // go to the page as the patch the stream would have sent, and the same transcript is
                // not written at all. Every reconnect used to redraw the open chat in full.
                incoming.dropEchoes()
                let had = details[id]
                details[id] = incoming
                report(incoming.state.summary, seq: r.seq)
                if let had, Self.changedItems(from: had.items, to: incoming.items) > 3 {
                    detailSnapshotVersion[id, default: 0] += 1
                }
                if artifactsBySession[id] != incoming.artifacts { artifactsBySession[id] = incoming.artifacts }
                if progressBySession[id] != incoming.progress { progressBySession[id] = incoming.progress }
                touchDetail(id)
                evictDetails()
                if let sw = r.swarm {
                    swarms[sw.id] = keepingOlderPosts(sw)
                    if let p = sw.progress, progressBySession[sw.id] != p { progressBySession[sw.id] = p }
                    staleSwarms.remove(sw.id)
                } else if let swID = incoming.state.swarm, !swID.isEmpty,
                          swarms[swID] == nil || staleSwarms.contains(swID) {
                    Task { await self.ensureSwarm(swID) }
                } else if (incoming.state.subagents ?? 0) > 0, swarms[id] == nil {
                    // Opened before the list said it has subagents at work (a launch straight into it).
                    Task { await self.ensureSwarm(id) }
                }
                stale.remove(id)
                failed[id] = nil
            } catch is CancellationError {
                return
            } catch {
                guard loadGeneration[id] == gen else { return }
                NSLog("SWARM load %@ failed: %@", id, "\(error)")
                Telemetry.log("load_error", session: id, ms: Date().timeIntervalSince(started) * 1000,
                              ["error": error.localizedDescription])
                if details[id] == nil {
                    failed[id] = error.localizedDescription
                }
                lastError = error.localizedDescription
            }
            if loadGeneration[id] == gen {
                loading[id] = nil
                pendingSSEDuringLoad[id] = nil
            }
        }
        loading[id] = task
        await task.value
    }

    /// How many items were added, changed or dropped between two transcripts.
    private static func changedItems(from old: [Item], to new: [Item]) -> Int {
        if old == new { return 0 }
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var same = 0
        for item in new where before[item.id] == item { same += 1 }
        return (new.count - same) + (before.count - same)
    }

    /// Fetches the previous page of items (`?slim=1&limit=80&before=<oldest_id>`) and prepends them.
    func loadOlder(_ id: String) async {
        guard let current = details[id], current.hasOlder, let before = current.oldestId, !before.isEmpty else { return }
        guard !loadingOlder.contains(id) else { return }
        let gen = loadGeneration[id] ?? 0
        loadingOlder.insert(id)
        defer { loadingOlder.remove(id) }
        do {
            let r = try await api.detail(id, slim: true, limit: 80, before: before, includeSwarm: false)
            // Guard against a concurrent `load(force: true)` having replaced `details[id]` while fetching.
            guard (loadGeneration[id] ?? 0) == gen, details[id]?.oldestId == before else { return }
            details[id]?.prepend(r.detail.items, hasOlder: r.detail.hasOlder, oldestId: r.detail.oldestId)
        } catch {
            NSLog("SWARM loadOlder %@ failed: %@", id, "\(error)")
        }
    }

    /// A session page carries only the newest board posts; the older ones the Board pane already
    /// loaded stay.
    private func keepingOlderPosts(_ sw: SwarmDetail) -> SwarmDetail {
        guard let have = swarms[sw.id]?.board, let first = sw.board.first?.seq,
              let oldest = have.first?.seq, oldest < first else { return sw }
        var out = sw
        out.board = have.filter { $0.seq < first } + sw.board
        return out
    }

    /// Ensures full swarm detail (including board history) is loaded when opening the Board tab or missing locally.
    func ensureSwarm(_ coord: String) async {
        guard !loadingSwarm.contains(coord) else { return }
        loadingSwarm.insert(coord)
        defer { loadingSwarm.remove(coord) }
        if let sw = try? await api.swarm(coord) {
            swarms[sw.id] = sw
            staleSwarms.remove(sw.id)
            return
        }
        // Fallback for an older runner without GET /v1/swarms/<coord>.
        if let r = try? await api.detail(coord, slim: true, limit: 1, before: nil, includeSwarm: true), let sw = r.swarm {
            swarms[sw.id] = sw
            staleSwarms.remove(sw.id)
        }
    }

    /// Low-priority background warm-up of the top 2–3 active/recent workers so opening a subagent is instant.
    func prefetchWorkers(for swarmID: String, excluding current: String, maxCount: Int = 3) {
        guard let members = swarms[swarmID]?.members, !members.isEmpty else { return }
        let priority: (Member) -> Int = { m in
            switch self.agentState(m) {
            case .asking: 0
            case .working, .speaking: 1
            case .idle, .watching: 2
            case .stopped: 3
            }
        }
        let candidates = members
            .filter { m in
                guard let conv = m.conversation, conv != current else { return false }
                return details[conv] == nil && loading[conv] == nil
            }
            .sorted { a, b in
                let pa = priority(a), pb = priority(b)
                if pa != pb { return pa < pb }
                return (a.updated ?? 0) > (b.updated ?? 0)
            }
            .prefix(maxCount)
            .compactMap(\.conversation)

        guard !candidates.isEmpty else { return }
        for id in candidates {
            Task(priority: .utility) { [weak self] in
                await self?.load(id)
            }
        }
    }

    private func apply(_ e: ServerEvent) {
        Perf.time("event." + (e.type ?? "")) { applyEvent(e) }
    }

    private func applyEvent(_ e: ServerEvent) {
        if let s = e.seq { seq = s }
        switch e.type ?? "" {
        case "reset":
            if let b = e.boot { boot = b }
            agentStates.restartStream()
            removedItems.removeAll()
            Task {
                try? await refreshList()
                await refreshActiveAfterReconnect()
                await warmDetails()
            }
        case "list":
            Task { try? await refreshList() }
        case "items":
            guard let id = e.session else { return }
            if let sent = awaitingReply[id], (e.upsert ?? []).contains(where: { $0.kind != "user" }) {
                awaitingReply[id] = nil
                Telemetry.log("first_reply", session: id, ms: Date().timeIntervalSince(sent) * 1000)
            }
            if let gone = e.remove, !gone.isEmpty {
                if removedItems.count > 2000 { removedItems.removeAll() }
                for item in gone { removedItems.insert("\(id)/\(item)") }
            }
            if pendingSSEDuringLoad[id] != nil {
                pendingSSEDuringLoad[id]?.append((seq: e.seq ?? Int.max, upsert: e.upsert ?? [], remove: e.remove ?? []))
            }
            details[id]?.apply(upsert: e.upsert ?? [], remove: e.remove ?? [])
        case "state":
            guard var st = e.state else { return }
            if st.models == nil {
                st.models = details[st.id]?.state.models ?? meta?.models
            }
            if let existing = sessions.first(where: { $0.id == st.id }) {
                if st.sortAt == nil { st.sortAt = existing.sortAt }
                if st.unreadAt == nil { st.unreadAt = existing.unreadAt }
                if st.readAt == nil { st.readAt = existing.readAt }
                if st.pinnedAt == nil { st.pinnedAt = existing.pinnedAt }
            }
            let updatedSummary = applyingOptimisticRead(st.summary)
            st.readAt = updatedSummary.readAt
            // A loaded chat that started a subagent: its overview (where the subagent shows) was not
            // loaded with it, since a chat leading no board has none until then.
            if (st.subagents ?? 0) > 0, details[st.id] != nil, swarms[st.id] == nil {
                Task { await self.ensureSwarm(st.id) }
            }
            details[st.id]?.state = st
            report(st.summary, seq: e.seq)
            var wasUnreadBefore = false
            var inTopLevelList = false
            if let i = sessions.firstIndex(where: { $0.id == st.id }) {
                let prev = sessions[i]
                wasUnreadBefore = isUnread(prev)
                inTopLevelList = true
                if prev != updatedSummary { sessions[i] = updatedSummary }
                if prev.effectiveSortAt != updatedSummary.effectiveSortAt || prev.isPinned != updatedSummary.isPinned
                    || prev.pinnedAt != updatedSummary.pinnedAt {
                    sessions = sortSessions(sessions)
                }
            }
            let isUnreadAfter = isUnread(updatedSummary)
            if visibleSessionIDs.contains(st.id), NotificationManager.shared.isAppActive, isUnreadAfter {
                markRead(st.id)
            } else if inTopLevelList {
                syncBadge(force: wasUnreadBefore != isUnreadAfter)
                if !isUnreadAfter {
                    NotificationManager.shared.clearDelivered(sessionID: st.id)
                }
            }
        case "swarm":
            guard let sw = e.swarm else { return }
            if let p = sw.progress, progressBySession[sw.id] != p { progressBySession[sw.id] = p }
            swarms[sw.id] = keepingOlderPosts(sw)
            staleSwarms.remove(sw.id)
        case "swarm_members":
            guard let coord = e.id ?? e.session, let members = e.members else { return }
            if var existing = swarms[coord] {
                existing.members = members
                if let t = e.title { existing.title = t }
                swarms[coord] = existing
            } else {
                swarms[coord] = SwarmDetail(id: coord, title: e.title, members: members, board: [])
            }
        case "swarm_members_delta":
            // Only a swarm already loaded can be patched; one not loaded yet comes whole when opened.
            guard let coord = e.id ?? e.session, let changed = e.members, let names = e.names else { return }
            guard var existing = swarms[coord] else {
                // The first one for a swarm carries every member: a chat's first subagents arrive this way.
                if !names.isEmpty, Set(changed.map(\.name)) == Set(names) {
                    let byName = Dictionary(changed.map { ($0.name, $0) }, uniquingKeysWith: { _, latest in latest })
                    swarms[coord] = SwarmDetail(id: coord, title: e.title, members: names.compactMap { byName[$0] }, board: [])
                }
                return
            }
            var byName = Dictionary(existing.members.map { ($0.name, $0) }, uniquingKeysWith: { _, latest in latest })
            for m in changed { byName[m.name] = m }
            existing.members = names.compactMap { byName[$0] }
            if let t = e.title { existing.title = t }
            swarms[coord] = existing
        case "swarm_board":
            guard let coord = e.id ?? e.session, let appended = e.append else { return }
            if var existing = swarms[coord] {
                var bySeq = Dictionary(existing.board.map { ($0.seq, $0) }, uniquingKeysWith: { _, latest in latest })
                for post in appended { bySeq[post.seq] = post }
                existing.board = bySeq.values.sorted { $0.seq < $1.seq }
                swarms[coord] = existing
            } else {
                swarms[coord] = SwarmDetail(id: coord, title: e.title, members: [], board: appended.sorted { $0.seq < $1.seq })
            }
        case "swarm_meta":
            guard let coord = e.id ?? e.session else { return }
            if var existing = swarms[coord] {
                if let channels = e.channels { existing.channels = channels }
                if let frames = e.frames { existing.frames = frames }
                if let attention = e.attention { existing.attention = attention }
                swarms[coord] = existing
            } else {
                swarms[coord] = SwarmDetail(
                    id: coord,
                    title: e.title,
                    members: [],
                    board: [],
                    channels: e.channels,
                    frames: e.frames,
                    attention: e.attention
                )
            }
        case "progress":
            guard let sid = e.session ?? e.id, let progress = e.progress else { return }
            if progressBySession[sid] != progress { progressBySession[sid] = progress }
        case "artifacts":
            guard let sid = e.session ?? e.id, let list = e.artifacts else { return }
            if artifactsBySession[sid] != list { artifactsBySession[sid] = list }
            details[sid]?.artifacts = list
        default:
            break
        }
    }

    /// A conversation's progress: what came for it directly, or with the swarm it leads.
    func progress(for sessionID: String) -> WorkProgress? {
        let p = progressBySession[sessionID] ?? swarms[sessionID]?.progress
        return p?.isEmpty == false ? p : nil
    }

    // MARK: Artifacts

    func artifacts(for sessionID: String) -> [ArtifactSummary] {
        artifactsBySession[sessionID] ?? details[sessionID]?.artifacts ?? []
    }

    func loadArtifacts(_ sessionID: String) async {
        if let list = try? await api.artifacts(sessionID) {
            artifactsBySession[sessionID] = list
            details[sessionID]?.artifacts = list
        }
    }

    func fetchArtifact(_ sessionID: String, relPath: String) async throws -> ArtifactDetailResponse {
        let res = try await api.artifact(sessionID, relPath: relPath)
        upsertArtifactSummary(res.artifact, in: sessionID)
        return res
    }

    @discardableResult
    func sendArtifactFeedback(_ sessionID: String, relPath: String, action: String, text: String? = nil) async throws -> ArtifactFeedbackResponse {
        let res = try await api.artifactFeedback(sessionID, relPath: relPath, action: action, text: text)
        if let updated = res.artifact {
            upsertArtifactSummary(updated, in: sessionID)
        }
        if let item = res.item, !removedItems.contains("\(sessionID)/\(item.id)") {
            details[sessionID]?.apply(upsert: [item], remove: [])
        }
        return res
    }

    private func upsertArtifactSummary(_ updated: ArtifactSummary, in sessionID: String) {
        var list = artifacts(for: sessionID)
        if let idx = list.firstIndex(where: { $0.relPath == updated.relPath || $0.id == updated.id }) {
            list[idx] = updated
        } else {
            list.insert(updated, at: 0)
        }
        artifactsBySession[sessionID] = list
        details[sessionID]?.artifacts = list
    }

    // MARK: Lookups

    func member(for id: String) -> (swarm: SwarmDetail, member: Member)? {
        guard let coord = swarmOfMember[id], let sw = swarms[coord],
              let m = sw.members.first(where: { $0.conversation == id }) else { return nil }
        return (sw, m)
    }

    /// What a conversation's agent is doing, for its mark. Every place that draws an agent (chat
    /// list, header, pane bars, member rows, the chat's agent chips, the board, the map) asks here and
    /// nowhere else, so they agree. `AgentStates` has the rules.
    func agentState(_ id: String) -> AgentState? {
        _ = agentStatesVersion
        let member = member(for: id)?.member
        let pinAsking = member == nil && pinnedWorkers.values.contains { $0.contains { $0.id == id && $0.asking == true } }
        return agentStates.state(id, member: member.map { ($0.state, $0.pose) }, pinAsking: pinAsking)
    }

    /// A member's state: the same as `agentState` of its conversation.
    func agentState(_ m: Member) -> AgentState {
        _ = agentStatesVersion
        return agentStates.state(m.id, member: (m.state, m.pose)) ?? AgentState(member: m.state, pose: m.pose)
    }

    /// What the app calls agent `agent` (a board id such as `notes-curator`, or `coordinator`) of
    /// `swarm`: the member's `label`, the lead's conversation title, never the bare id while a name is
    /// known. Every native view that names an agent by its id goes through this.
    func agentLabel(_ agent: String, in swarm: SwarmDetail?) -> String {
        let id = agent.hasPrefix("@") ? String(agent.dropFirst()) : agent
        if id == "coordinator", let swarm {
            let title = summary(swarm.id)?.title ?? swarm.title
            if let title, !title.isEmpty { return title }
            return "Coordinator"
        }
        return swarm?.members.first { $0.name == id }?.label ?? agentRef(id).name
    }

    /// The conversation of agent `agent` of `swarm`: the lead's is the swarm's own.
    func agentConversation(_ agent: String, in swarm: SwarmDetail?) -> String? {
        guard let swarm else { return nil }
        if agent == "coordinator" { return swarm.id }
        return swarm.members.first { $0.name == agent }?.conversation ?? agentRef(agent).conversation
    }

    private func coordinatorID(for id: String) -> String? {
        if let s = summary(id) {
            if let coord = s.swarm, !coord.isEmpty { return coord }
            if (s.members ?? 0) > 0 || (s.subagents ?? 0) > 0 { return id }
        }
        if swarms[id] != nil { return id }
        return member(for: id)?.swarm.id
    }

    /// A conversation's summary: its open detail's, which follows its events, with the chat list's
    /// title. The list is where a title arrives when the engine names a new conversation or the user
    /// renames one; the detail keeps the title it was loaded with (at first the first message), and
    /// the header capsule showed that while the sidebar showed the real one (2026-11-30). Every
    /// place that shows a conversation's title reads it here.
    func summary(_ id: String) -> SessionSummary? {
        summaries[id]
    }

    /// The swarm a conversation belongs to: its own if it leads one.
    /// When a conversation's summary already marks it as part of a swarm whose detail has not
    /// arrived yet (`swarms[coord] == nil`), returns a lightweight placeholder so the pane and
    /// toolbar tabs stay mounted in place across chat switches without a toolbar scale-in pop.
    /// Once loaded, an empty `members` list returns `nil`.
    func swarm(for id: String) -> SwarmDetail? {
        if let sw = swarms[id] { return sw.members.isEmpty ? nil : sw }
        if let coord = summary(id)?.swarm, !coord.isEmpty {
            if let sw = swarms[coord] { return sw.members.isEmpty ? nil : sw }
            return SwarmDetail(id: coord, title: summary(coord)?.title, members: [], board: [])
        }
        if let found = member(for: id)?.swarm {
            return found.members.isEmpty ? nil : found
        }
        if let s = summary(id), (s.members ?? 0) > 0 || (s.subagents ?? 0) > 0 {
            return SwarmDetail(id: id, title: s.title, members: [], board: [])
        }
        return nil
    }

    func canonicalModelID(_ raw: String?, in models: [ModelInfo]) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let pool = models.isEmpty ? (meta?.models ?? []) : models
        if let exact = pool.first(where: { $0.id.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return exact.id
        }
        if let byLabel = pool.first(where: {
            $0.label.caseInsensitiveCompare(trimmed) == .orderedSame
                || ($0.name?.caseInsensitiveCompare(trimmed) == .orderedSame)
        }) {
            return byLabel.id
        }
        return trimmed
    }

    func modelName(_ id: String?) -> String? {
        let pool = (meta?.models ?? []) + (meta?.claudeModels ?? [])
        guard let canonical = canonicalModelID(id, in: pool) else { return nil }
        return pool.first(where: { $0.id == canonical })?.label ?? prettyModel(canonical)
    }

    // MARK: Actions

    private func attempt(_ work: () async throws -> Void) async {
        do {
            try await work()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// The user's message as the transcript shows it before the runner has it: images from the
    /// draft cache, `local` "sending", and `queued` when it is expected to wait behind a running turn.
    private func localMessage(_ text: String, _ attachments: [Attachment], queued: Bool = false) -> (item: Item, images: [Attachment], draftKeys: [String]) {
        localSeq += 1
        let key = "local\(localSeq)"
        var localMedia: [MediaItem] = []
        var imageAttachments: [Attachment] = []
        var draftKeys: [String] = []
        for (idx, att) in attachments.enumerated() where att.isImage {
            let draftKey = "local-\(key)-\(idx)"
            ChatMediaCache.shared.saveDraft(att, key: draftKey)
            draftKeys.append(draftKey)
            let draftURL = "swarm://draft/\(draftKey)"
            // Your picture is kept by its hash, the key the runner gives it, so it never loads again.
            let mediaKey = ChatMediaCache.key(of: att.data)
            ChatMediaCache.shared.storeKeyed(att.data, mime: att.mime, key: mediaKey)
            let size = UIImage(data: att.data).map { ($0.size.width * $0.scale, $0.size.height * $0.scale) }
            localMedia.append(MediaItem(id: "\(key)-\(idx)", name: att.name, mime: att.mime, url: draftURL, thumbUrl: draftURL,
                                        w: size.map { Int($0.0) }, h: size.map { Int($0.1) }, key: mediaKey))
            imageAttachments.append(att)
        }
        let mine = Item(id: key, ord: 3_000_000_000 + Double(localSeq), kind: "user", text: text,
                        ts: Date().timeIntervalSince1970, live: true, queued: queued ? true : nil,
                        attachments: attachments.isEmpty ? nil : attachments.map(\.name),
                        media: localMedia.isEmpty ? nil : localMedia, local: "sending")
        return (mine, imageAttachments, draftKeys)
    }

    /// The message shows at once as "Sending" (or "Queued" when queued behind a running turn);
    /// the runner's copy replaces it, or it turns into "Not sent".
    func send(_ id: String, text: String, attachments: [Attachment], invert: Bool = false) async {
        pendingArchive.remove(id)
        NotificationManager.shared.recordInteraction()
        let now = Date().timeIntervalSince1970
        if let i = sessions.firstIndex(where: { $0.id == id }) {
            sessions[i].sortAt = max(sessions[i].effectiveSortAt, now)
            sessions[i].readAt = max(sessions[i].readAt ?? 0, now)
            sessions = sortSessions(sessions)
        }
        markRead(id, force: true)
        let working = details[id]?.state.working ?? sessions.first(where: { $0.id == id })?.working ?? false
        let hasQuestion = details[id]?.state.question != nil
        let defaultSteers = meta?.steering ?? true
        let steer = defaultSteers != invert
        // Only a genuinely queued send (!steer while working) goes into the Queued tray;
        // a steered send always stays a blue bubble, even on Claude Code where the runner cancels first.
        let expectQueued = working && !hasQuestion && !steer
        let (mine, imageAttachments, draftKeys) = localMessage(text, attachments, queued: expectQueued)
        let key = mine.id
        details[id]?.apply(upsert: [mine], remove: [])
        let started = Date()
        if !expectQueued { awaitingReply[id] = started }
        do {
            let sent = try await api.send(id, text: text, attachments: attachments, invert: invert)
            if sent?.queued == true { awaitingReply[id] = nil }
            Telemetry.log("send", session: id, ms: Date().timeIntervalSince(started) * 1000,
                          ["queued": sent?.queued ?? false, "invert": invert, "attachments": attachments.count])
            if let serverMedia = sent?.media {
                for (m, att) in zip(serverMedia, imageAttachments) {
                    ChatMediaCache.shared.storeRemote(att.data, mime: att.mime, for: m.url)
                    if let thumb = m.thumbUrl {
                        ChatMediaCache.shared.storeRemote(att.data, mime: att.mime, for: thumb)
                    }
                }
            }
            // The stream's copy is newer than the reply: keep it, and never revive one it removed.
            let known = details[id]?.items.contains { $0.id == sent?.id } ?? false
            let fresh = sent.flatMap { known || removedItems.contains("\(id)/\($0.id)") ? nil : $0 }
            details[id]?.apply(upsert: fresh.map { [$0] } ?? [], remove: [key])
            ChatMediaCache.shared.removeDrafts(draftKeys)
        } catch {
            var failed = mine
            failed.local = "failed"
            details[id]?.apply(upsert: [failed], remove: [])
            unsent[key] = (id, text, attachments, invert)
            lastError = error.localizedDescription
            awaitingReply[id] = nil
            Telemetry.log("send_error", session: id, ms: Date().timeIntervalSince(started) * 1000,
                          ["error": error.localizedDescription])
        }
    }

    /// Sends a message that did not go through again.
    func retry(_ key: String) async {
        if let pid = pendingNew.first(where: { $0.value.key == key })?.key {
            runCreate(pid)
            return
        }
        guard let (id, text, attachments, invert) = unsent.removeValue(forKey: key) else { return }
        ChatMediaCache.shared.removeDrafts(withPrefix: "local-\(key)-")
        details[id]?.apply(upsert: [], remove: [key])
        await send(id, text: text, attachments: attachments, invert: invert)
    }

    func discard(_ key: String) {
        if let (pid, p) = pendingNew.first(where: { $0.value.key == key }) {
            pendingNew[pid] = nil
            ChatMediaCache.shared.removeDrafts(p.draftKeys)
            details[pid] = nil
            drafts[""] = p.text
            draftRevision += 1
            return
        }
        guard let (id, _, _, _) = unsent.removeValue(forKey: key) else { return }
        ChatMediaCache.shared.removeDrafts(withPrefix: "local-\(key)-")
        details[id]?.apply(upsert: [], remove: [key])
    }

    /// Whether the runner took the stop.
    @discardableResult
    func cancel(_ id: String) async -> Bool {
        if Self.isPendingNew(id) {
            // Not made yet: stop the request; the message turns into "Not sent" and can go again.
            pendingNew[id]?.task?.cancel()
            return pendingNew[id] != nil
        }
        do {
            try await api.cancel(id)
            return true
        } catch {
            Telemetry.log("stop_failed", session: id, ["error": String(describing: error)])
            return false
        }
    }

    func setModel(_ id: String, model: String) async {
        await attempt {
            try await api.setModel(id, model: model)
            details[id]?.state.model = model
            if let i = sessions.firstIndex(where: { $0.id == id }) {
                sessions[i].model = model
            }
            for (coord, sw) in swarms.all {
                guard let m = sw.members.firstIndex(where: { $0.conversation == id }) else { continue }
                swarms[coord]?.members[m].model = model
            }
        }
    }

    /// Answers the question a conversation waits on. `payload` is the JSON body the web card
    /// built: {answers}, {decline} or {option}.
    func answer(_ questionID: String, payload: String, in id: String) async {
        NotificationManager.shared.recordInteraction()
        await attempt {
            try await api.answer(questionID, payload: Data(payload.utf8))
            if details[id]?.state.question?.id == questionID { details[id]?.state.question = nil }
            markRead(coordinatorID(for: id) ?? id, force: true)
        }
    }

    // MARK: New conversation without waiting
    //
    // Making a conversation takes the runner seconds (agy's session/new, the upload, then the first
    // send), and on a phone network the request itself can wait seconds more. So Send on Home opens
    // a placeholder conversation at once, with the message as "Sending", and the open chat moves to
    // the runner's conversation once it exists (`createdNew`). A failed create marks the message
    // "Not sent"; Retry makes it again, Discard puts the text back in Home's composer.

    struct PendingNew {
        var text: String
        var attachments: [Attachment]
        var cwd: String?
        var model: String?
        var mode: String
        var key: String
        var draftKeys: [String]
        var task: Task<Void, Never>?
    }
    @ObservationIgnored private var pendingNew: [String: PendingNew] = [:]
    /// Placeholder id → the runner's conversation id, once it is made.
    var createdNew: [String: String] = [:]

    nonisolated static func isPendingNew(_ id: String) -> Bool { id.hasPrefix("new-") }

    /// Shows a new conversation with `text` as "Sending" and makes it in the background; returns its
    /// placeholder id, to open now.
    func startNew(text: String, attachments: [Attachment]) -> String {
        NotificationManager.shared.recordInteraction()
        let pid = "new-\(UUID().uuidString)"
        let (mine, _, draftKeys) = localMessage(text, attachments)
        let now = Date().timeIntervalSince1970
        let state = SessionState(id: pid, title: "", cwd: newFolder, role: "coordinator",
                                 source: newMode == "claude" ? "claude" : "cli", swarm: nil, working: true,
                                 waitingOnYou: false, pinned: nil, section: nil, updated: now, readAt: now,
                                 preview: text, model: newModel, members: nil, shape: nil, face: nil, color: nil,
                                 models: nil, question: nil, canSend: true, offline: nil)
        details[pid] = SessionDetail(state: state, items: [mine])
        pendingNew[pid] = PendingNew(text: text, attachments: attachments, cwd: newFolder, model: newModel,
                                     mode: newMode, key: mine.id, draftKeys: draftKeys)
        newModel = nil
        runCreate(pid)
        return pid
    }

    private func runCreate(_ pid: String) {
        guard let p = pendingNew[pid], let detail = details[pid],
              var mine = detail.items.first(where: { $0.id == p.key }) else { return }
        mine.local = "sending"
        details[pid]?.apply(upsert: [mine], remove: [])
        details[pid]?.state.working = true
        let task = Task { [weak self] in
            guard let self else { return }
            let started = Date()
            do {
                var s = try await self.api.create(text: p.text, cwd: p.cwd, model: p.model, mode: p.mode,
                                                  attachments: p.attachments)
                try Task.checkCancellation()
                Telemetry.log("create", session: s.id, ms: Date().timeIntervalSince(started) * 1000,
                              ["attachments": p.attachments.count])
                let now = Date().timeIntervalSince1970
                if s.sortAt == nil { s.sortAt = now }
                s.readAt = max(s.readAt ?? 0, s.sortAt ?? now)
                if !self.sessions.contains(where: { $0.id == s.id }) {
                    self.sessions.insert(s, at: 0)
                    self.sessions = self.sortSessions(self.sessions)
                }
                self.syncBadge()
                await self.load(s.id, force: true)
                self.pendingNew[pid] = nil
                self.createdNew[pid] = s.id
                // The page shows the placeholder until the chat has moved over.
                try? await Task.sleep(for: .seconds(2))
                self.details[pid] = nil
                ChatMediaCache.shared.removeDrafts(p.draftKeys)
            } catch {
                guard self.pendingNew[pid] != nil else { return }
                mine.local = "failed"
                self.details[pid]?.apply(upsert: [mine], remove: [])
                self.details[pid]?.state.working = false
                if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                    self.lastError = error.localizedDescription
                }
                Telemetry.log("create_error", ms: Date().timeIntervalSince(started) * 1000,
                              ["error": error.localizedDescription])
            }
        }
        pendingNew[pid]?.task = task
    }

    func organize(_ id: String, _ change: [String: Any]) async {
        // Show it at once; the list event confirms it.
        var needsSort = false
        let archivedNow = change["archived"] as? Bool == true
        let unarchiving = change["archived"] as? Bool == false
        let deferredArchive = archivedNow && isInTurn(id)
        let archiveImmediate = archivedNow && !deferredArchive
        let pinning = (change["pinned"] as? Double) != nil || (change["pinned"] as? Bool == true)
        if pinning && !unarchiving {
            let isArchivedWorker = member(for: id).map { ["stopped", "killed"].contains($0.member.state) } ?? false
            if archivedNow || pendingArchive.contains(id) || archived.contains(where: { $0.id == id }) || isArchivedWorker { return }
        }
        if deferredArchive {
            pendingArchive.insert(id)
        } else if archiveImmediate || unarchiving {
            pendingArchive.remove(id)
        }
        let unpinning = archiveImmediate || (!deferredArchive && change["pinned"] as? Bool == false)
        if let i = sessions.firstIndex(where: { $0.id == id }) {
            if let at = change["pinned"] as? Double, !archivedNow {
                sessions[i].pinned = true
                sessions[i].pinnedAt = at
                needsSort = true
            } else if unpinning {
                sessions[i].pinned = false
                sessions[i].pinnedAt = nil
                needsSort = true
            }
            if change.keys.contains("section") { sessions[i].section = change["section"] as? String }
            if let t = change["title"] as? String, !t.isEmpty { sessions[i].title = t }
            if change.keys.contains("shape") { sessions[i].shape = change["shape"] as? String }
            if change.keys.contains("face") { sessions[i].face = change["face"] as? String }
            if change.keys.contains("color") { sessions[i].color = change["color"] as? String }
            if archiveImmediate { archived.insert(sessions.remove(at: i), at: 0) }
        } else if unarchiving, let i = archived.firstIndex(where: { $0.id == id }) {
            var row = archived.remove(at: i)
            row.pinned = false
            row.pinnedAt = nil
            sessions.append(row)
            needsSort = true
        }
        if unpinning {
            if details[id] != nil {
                details[id]?.state.pinned = false
                details[id]?.state.pinnedAt = nil
            }
            for i in sessions.indices where sessions[i].pinnedWorkers?.contains(where: { $0.id == id }) == true {
                sessions[i].pinnedWorkers?.removeAll { $0.id == id }
            }
        } else if unarchiving, details[id] != nil {
            details[id]?.state.pinned = false
            details[id]?.state.pinnedAt = nil
        }
        if let t = change["title"] as? String {
            for (coord, sw) in swarms.all {
                guard let m = sw.members.firstIndex(where: { $0.conversation == id }) else { continue }
                swarms[coord]?.members[m].title = t.isEmpty ? nil : t
            }
            if !t.isEmpty, details[id] != nil { details[id]?.state.title = t }
        }
        // An idle worker archived or brought back updates immediately; a working worker stays active until its turn ends.
        if let a = change["archived"] as? Bool, !(a && deferredArchive) {
            for (coord, sw) in swarms.all where coord != id {
                guard let m = sw.members.firstIndex(where: { $0.conversation == id }) else { continue }
                if a || ["stopped", "killed"].contains(sw.members[m].state) {
                    swarms[coord]?.members[m].state = a ? "killed" : "waiting"
                }
            }
        }
        if needsSort { sessions = sortSessions(sessions) }
        syncBadge(force: archiveImmediate)
        if archiveImmediate {
            NotificationManager.shared.clearDelivered(sessionID: id)
        }
        if change.keys.contains("shape") || change.keys.contains("face") || change.keys.contains("color") {
            if details[id] != nil {
                if change.keys.contains("shape") { details[id]?.state.shape = change["shape"] as? String }
                if change.keys.contains("face") { details[id]?.state.face = change["face"] as? String }
                if change.keys.contains("color") { details[id]?.state.color = change["color"] as? String }
            }
            for (coord, sw) in swarms.all {
                guard let m = sw.members.firstIndex(where: { $0.conversation == id }) else { continue }
                if change.keys.contains("shape") { swarms[coord]?.members[m].shape = change["shape"] as? String }
                if change.keys.contains("face") { swarms[coord]?.members[m].face = change["face"] as? String }
                if change.keys.contains("color") { swarms[coord]?.members[m].color = change["color"] as? String }
            }
        }
        if let s = change["section"] as? String, !sections.contains(s) { sections.append(s) }
        await attempt { try await api.organize(id, change) }
    }

    func renameSection(_ old: String, to new: String) async {
        await attempt { try await api.renameSection(old, to: new) }
        try? await refreshList()
    }

    func deleteSection(_ name: String) async {
        await attempt { try await api.setSections(sections.filter { $0 != name }) }
        try? await refreshList()
    }
}
