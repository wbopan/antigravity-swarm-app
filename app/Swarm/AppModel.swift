import Foundation
import Observation

/// Everything the app shows, kept current from swarmd's event stream.
@MainActor
@Observable
final class AppModel {
    /// The settings sheet, opened from the new-chat screen or the Mac's app menu.
    var showSettings = false
    /// When each conversation was last looked at, for the sidebar's unread dot.
    private var seen: [String: Double] = UserDefaults.standard.dictionary(forKey: "seen") as? [String: Double] ?? [:]
    /// Anything older than the first launch with unread tracking counts as read.
    private let seenSince: Double = {
        let d = UserDefaults.standard
        if d.object(forKey: "seenSince") == nil { d.set(Date().timeIntervalSince1970, forKey: "seenSince") }
        return d.double(forKey: "seenSince")
    }()

    func isUnread(_ s: SessionSummary) -> Bool { s.updated > (seen[s.id] ?? seenSince) }

    func markSeen(_ s: SessionSummary) {
        guard isUnread(s) else { return }
        seen[s.id] = s.updated
        UserDefaults.standard.set(seen, forKey: "seen")
    }
    var sessions: [SessionSummary] = []
    var sections: [String] = []
    var details: [String: SessionDetail] = [:]
    var swarms: [String: SwarmDetail] = [:]
    var meta: Meta?
    var connected = false
    var lastError: String?
    var loadedOnce = false
    /// Unsent composer text keyed by session id (empty string for Home).
    var drafts: [String: String] = [:]
    /// Currently visible conversation id; reconnect/reset prioritizes refreshing this one first.
    @ObservationIgnored var activeSessionID: String?

    /// What the next new conversation starts with.
    var newModel: String? {
        didSet { UserDefaults.standard.set(newModel, forKey: "newModel") }
    }
    var newFolder: String? {
        didSet { UserDefaults.standard.set(newFolder, forKey: "newFolder") }
    }
    var newSwarm: Bool {
        didSet { UserDefaults.standard.set(newSwarm, forKey: "newSwarm") }
    }

    var base: String {
        didSet { UserDefaults.standard.set(base, forKey: "base"); restart() }
    }
    var token: String {
        didSet { UserDefaults.standard.set(token, forKey: "token"); restart() }
    }

    private var boot = ""
    private var seq = 0
    private var loop: Task<Void, Never>?
    private var loading: [String: Task<Void, Never>] = [:]
    private var loadingOlder = Set<String>()
    private var loadingSwarm = Set<String>()
    /// Cached sessions invalidated by a reconnect/reset; refreshed lazily when opened.
    private var stale = Set<String>()
    private var localSeq = 0
    private var unsent: [String: (String, String, [Attachment], Bool)] = [:]
    /// When a message went out, per conversation, until the first reply step arrives.
    @ObservationIgnored private var awaitingReply: [String: Date] = [:]
    /// Conversations whose last fetch failed, with the reason.
    var failed: [String: String] = [:]

    var api: API { API(base: base, token: token) }

    init() {
        let d = UserDefaults.standard
        base = d.string(forKey: "base").flatMap { $0.isEmpty ? nil : $0 } ?? API.defaultBase
        token = d.string(forKey: "token").flatMap { $0.isEmpty ? nil : $0 } ?? API.defaultToken
        newModel = d.string(forKey: "newModel")
        newFolder = d.string(forKey: "newFolder")
        newSwarm = d.bool(forKey: "newSwarm")
    }

    // MARK: Connection

    func start() {
        Telemetry.shared.api = { [weak self] in self?.api ?? API(base: API.defaultBase, token: API.defaultToken) }
        guard loop == nil else { return }
        loop = Task { [weak self] in await self?.run() }
    }

    func restart() {
        loop?.cancel()
        loop = nil
        boot = ""
        start()
    }

    private func run() async {
        var delay: Double = 1
        while !Task.isCancelled {
            do {
                try await refreshList()
                if meta == nil, let m = try? await api.meta() { meta = m }
                await refreshActiveAfterReconnect()
                connected = true
                lastError = nil
                delay = 1
                for try await event in api.events(since: seq, boot: boot) {
                    if Task.isCancelled { return }
                    apply(event)
                }
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                connected = false
                lastError = error.localizedDescription
                Telemetry.log("disconnect", ["error": error.localizedDescription, "retry_in": delay])
            }
            try? await Task.sleep(for: .seconds(delay))
            delay = min(delay * 2, 15)
        }
    }

    /// Marks off-screen cached sessions stale instead of serially refetching every opened conversation on reconnect.
    private func refreshActiveAfterReconnect() async {
        stale.formUnion(details.keys)
        guard let active = activeSessionID else { return }
        if details[active] != nil {
            stale.remove(active)
            await load(active, force: true)
        }
    }

    func refreshList() async throws {
        let list = try await api.sessions()
        sessions = list.sessions
        sections = list.sections ?? []
        // The list is a snapshot at list.seq: the stream picks up from there.
        if boot != list.boot {
            boot = list.boot
            seq = list.seq
        } else {
            seq = max(seq, list.seq)
        }
        loadedOnce = true
    }

    /// The fetch runs in its own task: a view that disappears mid-request must not cancel it for the next one.
    func load(_ id: String, force: Bool = false) async {
        let isStale = stale.contains(id)
        if !force, details[id] != nil {
            if isStale {
                stale.remove(id)
                Task { await self.load(id, force: true) }
            }
            return
        }
        if let running = loading[id] { return await running.value }
        let coord = coordinatorID(for: id)
        let needSwarm = coord.map { swarms[$0] == nil } ?? false
        let cached = details[id] != nil
        let task = Task {
            let started = Date()
            do {
                let r = try await api.detail(id, slim: true, limit: 80, before: nil, includeSwarm: needSwarm)
                Telemetry.log("load", session: id, ms: Date().timeIntervalSince(started) * 1000,
                              ["cached": cached, "items": r.detail.items.count, "swarm": needSwarm])
                var incoming = r.detail
                // Preserve any unsent/sending local items across a background refresh.
                if let existing = details[id] {
                    let locals = existing.items.filter { $0.local != nil }
                    if !locals.isEmpty {
                        incoming.apply(upsert: locals, remove: [])
                    }
                }
                details[id] = incoming
                if let sw = r.swarm { swarms[sw.id] = sw }
                stale.remove(id)
                failed[id] = nil
            } catch {
                NSLog("SWARM load %@ failed: %@", id, "\(error)")
                Telemetry.log("load_error", session: id, ms: Date().timeIntervalSince(started) * 1000,
                              ["error": error.localizedDescription])
                if details[id] == nil {
                    failed[id] = error.localizedDescription
                }
                lastError = error.localizedDescription
            }
            loading[id] = nil
        }
        loading[id] = task
        await task.value
    }

    /// Fetches the previous page of items (`?slim=1&limit=80&before=<oldest_id>`) and prepends them.
    func loadOlder(_ id: String) async {
        guard let current = details[id], current.hasOlder, let before = current.oldestId, !before.isEmpty else { return }
        guard !loadingOlder.contains(id) else { return }
        loadingOlder.insert(id)
        defer { loadingOlder.remove(id) }
        do {
            let r = try await api.detail(id, slim: true, limit: 80, before: before, includeSwarm: false)
            details[id]?.prepend(r.detail.items, hasOlder: r.detail.hasOlder, oldestId: r.detail.oldestId)
        } catch {
            NSLog("SWARM loadOlder %@ failed: %@", id, "\(error)")
        }
    }

    /// Ensures full swarm detail (including board history) is loaded when opening the Board tab or missing locally.
    func ensureSwarm(_ coord: String) async {
        guard !loadingSwarm.contains(coord) else { return }
        loadingSwarm.insert(coord)
        defer { loadingSwarm.remove(coord) }
        if let sw = try? await api.swarm(coord) {
            swarms[sw.id] = sw
            return
        }
        // Fallback for legacy swarmd without GET /v1/swarms/<coord>.
        if let r = try? await api.detail(coord, slim: true, limit: 1, before: nil, includeSwarm: true), let sw = r.swarm {
            swarms[sw.id] = sw
        }
    }

    /// Low-priority background warm-up of the top 2–3 active/recent workers so opening a subagent is instant.
    func prefetchWorkers(for swarmID: String, excluding current: String, maxCount: Int = 3) {
        guard let members = swarms[swarmID]?.members, !members.isEmpty else { return }
        let priority: (String) -> Int = { state in
            switch state {
            case "asking": 0
            case "working": 1
            case "waiting": 2
            default: 3
            }
        }
        let candidates = members
            .filter { m in
                guard let conv = m.conversation, conv != current else { return false }
                return details[conv] == nil && loading[conv] == nil
            }
            .sorted { a, b in
                let pa = priority(a.state), pb = priority(b.state)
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
            details[id]?.apply(upsert: e.upsert ?? [], remove: e.remove ?? [])
        case "state":
            guard let st = e.state else { return }
            details[st.id]?.state = st
            if let i = sessions.firstIndex(where: { $0.id == st.id }) { sessions[i] = st.summary }
        case "swarm":
            guard let sw = e.swarm else { return }
            swarms[sw.id] = sw
        case "swarm_members":
            guard let coord = e.id ?? e.session, let members = e.members else { return }
            if var existing = swarms[coord] {
                existing.members = members
                if let t = e.title { existing.title = t }
                swarms[coord] = existing
            } else {
                swarms[coord] = SwarmDetail(id: coord, title: e.title, members: members, board: [])
            }
        case "swarm_board":
            guard let coord = e.id ?? e.session, let appended = e.append else { return }
            if var existing = swarms[coord] {
                var bySeq = Dictionary(uniqueKeysWithValues: existing.board.map { ($0.seq, $0) })
                for post in appended { bySeq[post.seq] = post }
                existing.board = bySeq.values.sorted { $0.seq < $1.seq }
                swarms[coord] = existing
            } else {
                swarms[coord] = SwarmDetail(id: coord, title: e.title, members: [], board: appended.sorted { $0.seq < $1.seq })
            }
        default:
            break
        }
    }

    // MARK: Lookups

    private func coordinatorID(for id: String) -> String? {
        if let s = summary(id) {
            if let coord = s.swarm, !coord.isEmpty { return coord }
            if (s.members ?? 0) > 0 { return id }
        }
        return swarms[id] != nil ? id : nil
    }

    func summary(_ id: String) -> SessionSummary? {
        details[id]?.state.summary ?? sessions.first(where: { $0.id == id })
    }

    /// The swarm a conversation belongs to: its own if it leads one.
    func swarm(for id: String) -> SwarmDetail? {
        if let sw = swarms[id], !sw.members.isEmpty { return sw }
        if let coord = summary(id)?.swarm { return swarms[coord] }
        return nil
    }

    func modelName(_ id: String?) -> String? {
        guard let id else { return nil }
        return meta?.models.first(where: { $0.id == id })?.label ?? prettyModel(id)
    }

    // MARK: Actions

    private func attempt(_ work: () async throws -> Void) async {
        do {
            try await work()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// The message shows at once as "Sending"; swarmd's copy replaces it, or it turns into "Not sent".
    func send(_ id: String, text: String, attachments: [Attachment], invert: Bool = false) async {
        localSeq += 1
        let key = "local\(localSeq)"
        var localMedia: [MediaItem] = []
        var imageAttachments: [Attachment] = []
        for (idx, att) in attachments.enumerated() where att.isImage {
            let draftKey = "local-\(key)-\(idx)"
            ChatMediaCache.shared.saveDraft(att, key: draftKey)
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
            details[id]?.apply(upsert: sent.map { [$0] } ?? [], remove: [key])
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
        details[id]?.apply(upsert: [], remove: [key])
        await send(id, text: text, attachments: attachments, invert: invert)
    }

    func discard(_ key: String) {
        guard let (id, _, _, _) = unsent.removeValue(forKey: key) else { return }
        details[id]?.apply(upsert: [], remove: [key])
    }

    func cancel(_ id: String) async {
        try? await api.cancel(id)
    }

    func setModel(_ id: String, model: String) async {
        await attempt {
            try await api.setModel(id, model: model)
            details[id]?.state.model = model
        }
    }

    func answer(_ question: Question, option: String, in id: String) async {
        await attempt {
            try await api.answer(question.id, option: option)
            details[id]?.state.question = nil
        }
    }

    func create(text: String, attachments: [Attachment]) async throws -> String {
        let s = try await api.create(text: text, cwd: newFolder, model: newModel, swarm: newSwarm, attachments: attachments)
        if !sessions.contains(where: { $0.id == s.id }) { sessions.insert(s, at: 0) }
        await load(s.id, force: true)
        return s.id
    }

    func organize(_ id: String, _ change: [String: Any]) async {
        // Show it at once; the list event confirms it.
        if let i = sessions.firstIndex(where: { $0.id == id }) {
            if let p = change["pinned"] as? Bool { sessions[i].pinned = p }
            if change.keys.contains("section") { sessions[i].section = change["section"] as? String }
            if let t = change["title"] as? String, !t.isEmpty { sessions[i].title = t }
            if change["archived"] as? Bool == true { sessions.remove(at: i) }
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
