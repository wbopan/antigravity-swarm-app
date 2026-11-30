import Foundation
import Observation
import UIKit

/// Everything the app shows, kept current from the runner's event stream.
@MainActor
@Observable
final class AppModel {
    /// The settings sheet on iPhone and iPad (the Mac opens its Settings window instead).
    var showSettings = false
    /// Local optimistic read watermarks so unread dots vanish instantly before the `/read` round-trip.
    private var optimisticReadAt: [String: Double] = [:]
    @ObservationIgnored private var lastReadPostedAt: [String: Date] = [:]

    /// Workers pinned under their coordinator in the chat list, by coordinator (swarm) id, in pin
    /// order. the runner keeps them (`pinned_workers` on the coordinator's row), so the iPhone, iPad
    /// and Mac show the same pins.
    typealias PinnedWorker = Swarm.PinnedWorker
    var pinnedWorkers: [String: [PinnedWorker]] {
        var out: [String: [PinnedWorker]] = [:]
        for s in sessions { if let pins = s.pinnedWorkers, !pins.isEmpty { out[s.id] = pins } }
        return out
    }

    /// The `pinned` value to send: the time when pinning (it orders the pinned rows), false to unpin.
    static func pinValue(_ on: Bool, at: Double? = nil) -> Any {
        on ? (at.flatMap { $0 > 0 ? $0 : nil } ?? Date().timeIntervalSince1970) : false
    }

    func isPinnedWorker(_ id: String, in swarmID: String) -> Bool {
        pinnedWorkers[swarmID]?.contains { $0.id == id } == true
    }

    func togglePinnedWorker(_ id: String, name: String, in swarmID: String) {
        let pinning = !isPinnedWorker(id, in: swarmID)
        if let i = sessions.firstIndex(where: { $0.id == swarmID }) {
            var list = sessions[i].pinnedWorkers ?? []
            if pinning { list.append(PinnedWorker(id: id, name: name)) } else { list.removeAll { $0.id == id } }
            sessions[i].pinnedWorkers = list
        }
        let value: Any = pinning ? Date().timeIntervalSince1970 : false
        Task { await organize(id, ["pinned": value]) }
    }

    /// The icon a pinned worker last showed, kept on the device so the chat list draws it at launch,
    /// before its coordinator's swarm has loaded.
    @ObservationIgnored private var pinLooks: [String: [String]] =
        UserDefaults.standard.dictionary(forKey: "pinLooks") as? [String: [String]] ?? [:]

    func pinnedLook(_ pin: PinnedWorker, in swarmID: String) -> Look {
        if let members = swarms[swarmID]?.members, let m = members.first(where: { $0.conversation == pin.id }) {
            return Looks.members(members)[m.name] ?? Looks.member(m)
        }
        if let saved = pinLooks[pin.id], saved.count == 3 { return Look(shape: saved[0], face: saved[1], hex: saved[2]) }
        return Look(hex: IconPalette.auto[0])
    }

    private func rememberPinLooks() {
        var changed = false
        for (coord, pins) in pinnedWorkers {
            guard let members = swarms[coord]?.members, !members.isEmpty else { continue }
            for pin in pins where members.contains(where: { $0.conversation == pin.id }) {
                let look = pinnedLook(pin, in: coord)
                if pinLooks[pin.id] != [look.shape, look.face, look.hex] {
                    pinLooks[pin.id] = [look.shape, look.face, look.hex]
                    changed = true
                }
            }
        }
        if changed { UserDefaults.standard.set(pinLooks, forKey: "pinLooks") }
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
        guard !id.isEmpty else { return }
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
        // access before evaluating the right side, a fatal exclusivity conflict (a crash on send).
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
    var sessions: [SessionSummary] = []
    /// Archived conversations, newest first, for the chat list's collapsed Archived section.
    var archived: [SessionSummary] = []
    var sections: [String] = []
    var details: [String: SessionDetail] = [:]
    /// Incremented whenever `load(id, force: true)` replaces an already-loaded session detail so
    /// `ChatView` reconciles via a non-animated full snapshot instead of a mass animated patch.
    var detailSnapshotVersion: [String: Int] = [:]
    var swarms: [String: SwarmDetail] = [:] {
        didSet { rememberPinLooks() }
    }
    /// What every conversation's own runner last said it is doing: the single source of each agent's
    /// mark, read through `agentState(_:)`.
    private(set) var agentStates = AgentStates()
    var artifactsBySession: [String: [ArtifactSummary]] = [:]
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
    @ObservationIgnored private let maxCachedDetails = 24
    @ObservationIgnored private nonisolated(unsafe) var memoryWarningObserver: NSObjectProtocol?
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
        let d = UserDefaults.standard
        base = API.configuredBase
        token = API.configuredToken
        newFolder = d.string(forKey: "newFolder")
        newMode = d.string(forKey: "newMode") == "claude" ? "claude" : "chat"
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMemoryWarning() }
        }
    }

    deinit {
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
            if remaining > limit, !protected.contains(id), details.removeValue(forKey: id) != nil {
                stale.remove(id)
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
                    if let m = try? await api.meta() { meta = m }
                    await refreshActiveAfterReconnect()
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

    func refreshList() async throws {
        let list = try await api.sessions()
        sessions = sortSessions(list.sessions.map(applyingOptimisticRead))
        archived = list.archived ?? []
        var states = agentStates
        if boot != list.boot { states.restartStream() }
        for s in list.sessions { states.report(s, seq: list.seq) }
        if states != agentStates { agentStates = states }
        sections = list.sections ?? []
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
    func load(_ id: String, force: Bool = false) async {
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
                Telemetry.log("load", session: id, ms: Date().timeIntervalSince(started) * 1000,
                              ["cached": cached, "items": r.detail.items.count, "swarm": needSwarm])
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
                details[id] = incoming
                agentStates.report(incoming.state.summary, seq: r.seq)
                if cached {
                    detailSnapshotVersion[id, default: 0] += 1
                }
                artifactsBySession[id] = incoming.artifacts
                touchDetail(id)
                evictDetails()
                if let sw = r.swarm {
                    swarms[sw.id] = keepingOlderPosts(sw)
                    staleSwarms.remove(sw.id)
                } else if let swID = incoming.state.swarm, !swID.isEmpty,
                          swarms[swID] == nil || staleSwarms.contains(swID) {
                    Task { await self.ensureSwarm(swID) }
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
        if let s = e.seq { seq = s }
        switch e.type ?? "" {
        case "reset":
            if let b = e.boot { boot = b }
            agentStates.restartStream()
            removedItems.removeAll()
            Task {
                try? await refreshList()
                await refreshActiveAfterReconnect()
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
            }
            let updatedSummary = applyingOptimisticRead(st.summary)
            st.readAt = updatedSummary.readAt
            details[st.id]?.state = st
            agentStates.report(st.summary, seq: e.seq)
            var wasUnreadBefore = false
            var inTopLevelList = false
            if let i = sessions.firstIndex(where: { $0.id == st.id }) {
                let prev = sessions[i]
                wasUnreadBefore = isUnread(prev)
                inTopLevelList = true
                sessions[i] = updatedSummary
                if prev.effectiveSortAt != updatedSummary.effectiveSortAt || prev.isPinned != updatedSummary.isPinned
                    || prev.pinnedAt != updatedSummary.pinnedAt {
                    sessions = sortSessions(sessions)
                }
            }
            let isUnreadAfter = isUnread(updatedSummary)
            if visibleSessionIDs.contains(st.id), NotificationManager.shared.isAppActive, isUnreadAfter {
                markRead(st.id)
            } else if inTopLevelList {
                if !wasUnreadBefore, isUnreadAfter {
                    NotificationManager.shared.notifyUnread(updatedSummary, question: st.question)
                }
                syncBadge(force: wasUnreadBefore != isUnreadAfter)
                if !isUnreadAfter {
                    NotificationManager.shared.clearDelivered(sessionID: st.id)
                }
            }
        case "swarm":
            guard let sw = e.swarm else { return }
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
            guard let coord = e.id ?? e.session, let changed = e.members, let names = e.names,
                  var existing = swarms[coord] else { return }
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
        case "artifacts":
            guard let sid = e.session ?? e.id, let list = e.artifacts else { return }
            artifactsBySession[sid] = list
            details[sid]?.artifacts = list
        default:
            break
        }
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
        for sw in swarms.values {
            if let m = sw.members.first(where: { $0.conversation == id }) {
                return (sw, m)
            }
        }
        return nil
    }

    /// What a conversation's agent is doing, for its mark. Every place that draws an agent (chat
    /// list, header, pane bars, member rows, the chat's agent chips, the board, the map) asks here and
    /// nowhere else, so they agree. `AgentStates` has the rules.
    func agentState(_ id: String) -> AgentState? {
        let member = member(for: id)?.member
        let pinAsking = member == nil && sessions.contains { $0.pinnedWorkers?.contains { $0.id == id && $0.asking == true } == true }
        return agentStates.state(id, member: member.map { ($0.state, $0.pose) }, pinAsking: pinAsking)
    }

    /// A member's state: the same as `agentState` of its conversation.
    func agentState(_ m: Member) -> AgentState {
        agentStates.state(m.id, member: (m.state, m.pose)) ?? AgentState(member: m.state, pose: m.pose)
    }

    private func coordinatorID(for id: String) -> String? {
        if let s = summary(id) {
            if let coord = s.swarm, !coord.isEmpty { return coord }
            if (s.members ?? 0) > 0 { return id }
        }
        if swarms[id] != nil { return id }
        return member(for: id)?.swarm.id
    }

    func summary(_ id: String) -> SessionSummary? {
        details[id]?.state.summary ?? sessions.first(where: { $0.id == id })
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
        if let s = summary(id), (s.members ?? 0) > 0 {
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

    /// The message shows at once as "Sending"; the runner's copy replaces it, or it turns into "Not sent".
    func send(_ id: String, text: String, attachments: [Attachment], invert: Bool = false) async {
        NotificationManager.shared.recordInteraction()
        let now = Date().timeIntervalSince1970
        if let i = sessions.firstIndex(where: { $0.id == id }) {
            sessions[i].sortAt = max(sessions[i].effectiveSortAt, now)
            sessions[i].readAt = max(sessions[i].readAt ?? 0, now)
            sessions = sortSessions(sessions)
        }
        markRead(id, force: true)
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
            localMedia.append(MediaItem(id: "\(key)-\(idx)", name: att.name, mime: att.mime, url: draftURL, thumbUrl: draftURL))
            imageAttachments.append(att)
        }
        let mine = Item(id: key, ord: 3_000_000_000 + Double(localSeq), kind: "user", text: text,
                        ts: Date().timeIntervalSince1970, live: true,
                        attachments: attachments.isEmpty ? nil : attachments.map(\.name),
                        media: localMedia.isEmpty ? nil : localMedia, local: "sending")
        details[id]?.apply(upsert: [mine], remove: [])
        let started = Date()
        awaitingReply[id] = started
        do {
            let sent = try await api.send(id, text: text, attachments: attachments, invert: invert)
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
        guard let (id, text, attachments, invert) = unsent.removeValue(forKey: key) else { return }
        ChatMediaCache.shared.removeDrafts(withPrefix: "local-\(key)-")
        details[id]?.apply(upsert: [], remove: [key])
        await send(id, text: text, attachments: attachments, invert: invert)
    }

    func discard(_ key: String) {
        guard let (id, _, _, _) = unsent.removeValue(forKey: key) else { return }
        ChatMediaCache.shared.removeDrafts(withPrefix: "local-\(key)-")
        details[id]?.apply(upsert: [], remove: [key])
    }

    /// Whether the runner took the stop.
    @discardableResult
    func cancel(_ id: String) async -> Bool {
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
            for (coord, sw) in swarms {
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

    func create(text: String, attachments: [Attachment]) async throws -> String {
        NotificationManager.shared.recordInteraction()
        var s = try await api.create(text: text, cwd: newFolder, model: newModel, mode: newMode, attachments: attachments)
        newModel = nil
        let now = Date().timeIntervalSince1970
        if s.sortAt == nil { s.sortAt = now }
        s.readAt = max(s.readAt ?? 0, s.sortAt ?? now)
        if !sessions.contains(where: { $0.id == s.id }) {
            sessions.insert(s, at: 0)
            sessions = sortSessions(sessions)
        }
        syncBadge()
        await load(s.id, force: true)
        return s.id
    }

    func organize(_ id: String, _ change: [String: Any]) async {
        // Show it at once; the list event confirms it.
        var needsSort = false
        let archivedNow = change["archived"] as? Bool == true
        if let i = sessions.firstIndex(where: { $0.id == id }) {
            if let at = change["pinned"] as? Double {
                sessions[i].pinned = true
                sessions[i].pinnedAt = at
                needsSort = true
            } else if change["pinned"] as? Bool == false {
                sessions[i].pinned = false
                sessions[i].pinnedAt = nil
                needsSort = true
            }
            if change.keys.contains("section") { sessions[i].section = change["section"] as? String }
            if let t = change["title"] as? String, !t.isEmpty { sessions[i].title = t }
            if change.keys.contains("shape") { sessions[i].shape = change["shape"] as? String }
            if change.keys.contains("face") { sessions[i].face = change["face"] as? String }
            if change.keys.contains("color") { sessions[i].color = change["color"] as? String }
            if archivedNow { archived.insert(sessions.remove(at: i), at: 0) }
        } else if change["archived"] as? Bool == false, let i = archived.firstIndex(where: { $0.id == id }) {
            sessions.append(archived.remove(at: i))
            needsSort = true
        }
        if let t = change["title"] as? String {
            for (coord, sw) in swarms {
                guard let m = sw.members.firstIndex(where: { $0.conversation == id }) else { continue }
                swarms[coord]?.members[m].title = t.isEmpty ? nil : t
            }
            if !t.isEmpty, details[id] != nil { details[id]?.state.title = t }
        }
        // A worker archived or brought back: the runner stops it (or lets it run again) and the next swarm snapshot says so.
        if let a = change["archived"] as? Bool {
            for (coord, sw) in swarms where coord != id {
                guard let m = sw.members.firstIndex(where: { $0.conversation == id }) else { continue }
                swarms[coord]?.members[m].state = a ? "killed" : "waiting"
            }
        }
        if needsSort { sessions = sortSessions(sessions) }
        syncBadge(force: archivedNow)
        if archivedNow {
            NotificationManager.shared.clearDelivered(sessionID: id)
        }
        if change.keys.contains("shape") || change.keys.contains("face") || change.keys.contains("color") {
            if details[id] != nil {
                if change.keys.contains("shape") { details[id]?.state.shape = change["shape"] as? String }
                if change.keys.contains("face") { details[id]?.state.face = change["face"] as? String }
                if change.keys.contains("color") { details[id]?.state.color = change["color"] as? String }
            }
            for (coord, sw) in swarms {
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
