import Foundation
import Observation
import SwiftUI
import UIKit
import UserNotifications

enum NotificationConstants {
    static let replyCategory = "SWARM_REPLY"
    static let questionCategory = "SWARM_QUESTION"
    static let replyAction = "SWARM_REPLY_ACTION"
    static let markReadAction = "SWARM_MARK_READ"

    static let deviceIDKey = "swarm.deviceID"
    static let pendingDraftsKey = "swarm.pendingNotificationDrafts"

    static let presenceHeartbeatSeconds: TimeInterval = 45
    static let idleTimeoutSeconds: TimeInterval = 180
}

/// Deep-link target produced when the user taps a notification or when a background question reply expires.
struct NotificationRoute: Equatable, Sendable {
    let id: UUID
    let sessionID: String
    let workerID: String?
    let requestID: String?

    init(id: UUID = UUID(), sessionID: String, workerID: String? = nil, requestID: String? = nil) {
        self.id = id
        self.sessionID = sessionID
        self.workerID = workerID
        self.requestID = requestID
    }
}

/// Sendable snapshot of notification `userInfo` extracted before crossing actor boundaries.
private struct NotificationPayload: Sendable {
    var kind: String?
    var sessionID: String?
    var workerID: String?
    var requestID: String?
    var answerKey: String?
    var title: String?

    static func parse(_ userInfo: [AnyHashable: Any], fallbackTitle: String? = nil) -> NotificationPayload {
        func str(_ key: String) -> String? {
            guard let v = userInfo[key] as? String else { return nil }
            let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let answerKey = str("question_other") ?? str("answer_key") ?? str("question_key")
        return NotificationPayload(
            kind: str("kind"),
            sessionID: str("session_id"),
            workerID: str("worker_id"),
            requestID: str("request_id"),
            answerKey: answerKey,
            title: fallbackTitle
        )
    }
}

/// Sets up the notification center before launch finishes, so a tapped notification is delivered.
final class SwarmAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        NotificationManager.shared.configureAtLaunch()
        application.applicationSupportsShakeToEdit = false
        return true
    }
}

/// Local notifications for conversations that turn unread while the app runs (posted from the event
/// stream; there is no push service), their Reply / Mark as Read actions and deep links, the app
/// icon badge, delivered-notification cleanup, and the runner's presence leases.
@MainActor
@Observable
final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()

    private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    var pendingRoute: NotificationRoute?

    /// True while this device is actively looking at Swarm (used for foreground suppression & read tracking).
    private(set) var isAppActive = true

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var configured = false
    @ObservationIgnored private var observersInstalled = false
    @ObservationIgnored private var lastBadgeCount: Int?
    @ObservationIgnored private var didRequestAuth = false

    // Presence state
    @ObservationIgnored private var sceneActive = true
    @ObservationIgnored private var macAppActive = true
    @ObservationIgnored private var screenLocked = false
    @ObservationIgnored private var isIdle = false
    @ObservationIgnored private var lastInteractionAt = Date()
    @ObservationIgnored private var activeSessionID: String?
    @ObservationIgnored private var lastReportedActive: Bool?
    @ObservationIgnored private var lastReportedSession: String?
    @ObservationIgnored private var lastPresenceSentAt: Date = .distantPast
    @ObservationIgnored private var presenceTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var appObservers: [NSObjectProtocol] = []
    @ObservationIgnored private nonisolated(unsafe) var distributedObservers: [NSObjectProtocol] = []

    /// Stable per-install UUID persisted in UserDefaults.
    nonisolated static var deviceID: String {
        let d = UserDefaults.standard
        if let existing = d.string(forKey: NotificationConstants.deviceIDKey), !existing.isEmpty {
            return existing
        }
        let created = UUID().uuidString.lowercased()
        d.set(created, forKey: NotificationConstants.deviceIDKey)
        return created
    }

    private override init() {
        super.init()
    }

    deinit {
        for obs in appObservers {
            NotificationCenter.default.removeObserver(obs)
        }
#if targetEnvironment(macCatalyst)
        if !distributedObservers.isEmpty,
           let cls = NSClassFromString("NSDistributedNotificationCenter") as? NSObject.Type,
           let center = cls.perform(NSSelectorFromString("defaultCenter"))?.takeUnretainedValue() as? NotificationCenter {
            for obs in distributedObservers {
                center.removeObserver(obs)
            }
        }
#endif
    }

    /// Must be called synchronously from `didFinishLaunchingWithOptions` before returning.
    func configureAtLaunch() {
        guard !configured else { return }
        configured = true

        let center = UNUserNotificationCenter.current()
        center.delegate = self

        let replyAction = UNTextInputNotificationAction(
            identifier: NotificationConstants.replyAction,
            title: "Reply",
            options: [],
            textInputButtonTitle: "Send",
            textInputPlaceholder: "Reply"
        )
        let answerAction = UNTextInputNotificationAction(
            identifier: NotificationConstants.replyAction,
            title: "Reply",
            options: [],
            textInputButtonTitle: "Send",
            textInputPlaceholder: "Answer"
        )
        let markReadAction = UNNotificationAction(
            identifier: NotificationConstants.markReadAction,
            title: "Mark as Read",
            options: []
        )

        let replyCategory = UNNotificationCategory(
            identifier: NotificationConstants.replyCategory,
            actions: [replyAction, markReadAction],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )
        let questionCategory = UNNotificationCategory(
            identifier: NotificationConstants.questionCategory,
            actions: [answerAction, markReadAction],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )
        center.setNotificationCategories([replyCategory, questionCategory])

        installActivityObservers()
        refreshAuthorizationStatus()
    }

    func attach(model: AppModel) {
        self.model = model
        configureAtLaunch()
    }

    // MARK: Authorization

    func requestAuthorization() {
        configureAtLaunch()
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            var status = settings.authorizationStatus
            #if DEBUG
            // `-noNotifyPrompt YES`: simulator screenshots without the permission alert on top.
            if UserDefaults.standard.bool(forKey: "noNotifyPrompt") { didRequestAuth = true }
            #endif
            if status == .notDetermined, !didRequestAuth {
                didRequestAuth = true
                _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
                status = await center.notificationSettings().authorizationStatus
            }
            authorizationStatus = status
        }
    }

    func refreshAuthorizationStatus() {
        Task {
            authorizationStatus = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        }
    }

    func handleSettingsAction() {
        if authorizationStatus == .notDetermined {
            didRequestAuth = false
            requestAuthorization()
            return
        }
        let target = URL(string: UIApplication.openNotificationSettingsURLString)
            ?? URL(string: UIApplication.openSettingsURLString)
        if let target {
            UIApplication.shared.open(target)
        }
    }

    var isAuthorizedForDisplay: Bool {
        isAuthorized(authorizationStatus)
    }

    private func isAuthorized(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .provisional, .ephemeral: true
        default: false
        }
    }

    // MARK: Local notifications

    /// A conversation turned unread while it is not on screen: say so, with its last words. One
    /// notification per conversation; a newer one replaces it.
    func notifyUnread(_ s: SessionSummary, question: Question?) {
        guard isAuthorizedForDisplay, !s.isWorker else { return }
        let content = UNMutableNotificationContent()
        content.title = s.title.isEmpty ? "Agentix" : s.title
        if question != nil { content.subtitle = "Needs your answer" }
        content.body = s.preview
        content.sound = .default
        content.threadIdentifier = s.id
        content.categoryIdentifier = question != nil ? NotificationConstants.questionCategory : NotificationConstants.replyCategory
        var info: [String: Any] = ["kind": "unread", "session_id": s.id]
        if let id = question?.id, !id.isEmpty { info["request_id"] = id }
        content.userInfo = info
        let req = UNNotificationRequest(identifier: "unread-\(s.id)", content: content, trigger: nil)
        Task { try? await UNUserNotificationCenter.current().add(req) }
    }

    // MARK: Deep-link routing

    func consumePendingRoute(_ id: UUID) {
        if pendingRoute?.id == id {
            pendingRoute = nil
        }
    }

    // MARK: Badge & delivered notification cleanup

    func updateBadge(_ count: Int, force: Bool = false) {
        let clamped = max(0, count)
        if !force, lastBadgeCount == clamped { return }
        lastBadgeCount = clamped
        Task {
            try? await UNUserNotificationCenter.current().setBadgeCount(clamped)
        }
    }

    /// Drops the cached badge value when a notification or notification action may have changed
    /// the OS icon badge outside `updateBadge`, ensuring the next sync writes through to `UNUserNotificationCenter`.
    func invalidateBadgeCache() {
        lastBadgeCount = nil
    }

    private nonisolated static let notificationSyncSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private struct NotificationSyncState: Decodable, Sendable {
        var activeAlerts: [String]
        var cleared: [String]
        var unreadCount: Int?
    }

    private func expandedClearTargets(for sessionIDs: Set<String>) -> Set<String> {
        var expanded = sessionIDs
        guard let model else { return expanded }
        for sid in sessionIDs {
            if let sw = model.swarm(for: sid) {
                expanded.insert(sw.id)
                for member in sw.members {
                    if let conv = member.conversation, !conv.isEmpty {
                        expanded.insert(conv)
                    }
                }
            }
        }
        return expanded
    }

    private func matchingDeliveredIdentifiers(
        in delivered: [UNNotification],
        targets: Set<String>
    ) -> [String] {
        guard !targets.isEmpty else { return [] }
        return delivered.compactMap { note -> String? in
            let content = note.request.content
            let info = NotificationPayload.parse(content.userInfo)
            if info.kind == "local_error" { return nil }
            if !content.threadIdentifier.isEmpty, targets.contains(content.threadIdentifier) {
                return note.request.identifier
            }
            if let sid = info.sessionID, targets.contains(sid) {
                return note.request.identifier
            }
            if let wid = info.workerID, targets.contains(wid) {
                return note.request.identifier
            }
            return nil
        }
    }

    func clearDelivered(sessionID: String) {
        guard !sessionID.isEmpty else { return }
        clearDelivered(sessionIDs: [sessionID])
    }

    func clearDelivered(sessionIDs: Set<String>) {
        guard !sessionIDs.isEmpty else { return }
        let targets = expandedClearTargets(for: sessionIDs)
        Task {
            let center = UNUserNotificationCenter.current()
            let delivered = await center.deliveredNotifications()
            let matching = matchingDeliveredIdentifiers(in: delivered, targets: targets)
            if !matching.isEmpty {
                center.removeDeliveredNotifications(withIdentifiers: matching)
            }
        }
    }

    /// Reconciles delivered notifications and the app icon badge when returning to foreground.
    func reconcileDelivered(sessions: [SessionSummary]) {
        if let model, model.loadedOnce {
            updateBadge(model.topLevelUnreadCount, force: true)
        }
        let readIDs = Set(sessions.compactMap { s -> String? in
            if let model {
                return model.isUnread(s) ? nil : s.id
            }
            return s.serverUnread ? nil : s.id
        })
        let localTargets = expandedClearTargets(for: readIDs)
        Task {
            let center = UNUserNotificationCenter.current()
            let delivered = await center.deliveredNotifications()
            guard !delivered.isEmpty else { return }

            var toRemove = Set(matchingDeliveredIdentifiers(in: delivered, targets: localTargets))
            let remaining = delivered.filter { note in
                guard !toRemove.contains(note.request.identifier) else { return false }
                let info = NotificationPayload.parse(note.request.content.userInfo)
                return info.kind != "local_error"
            }

            if !remaining.isEmpty, let syncState = await Self.fetchNotificationSyncState() {
                let activeSet = Set(syncState.activeAlerts)
                let clearedSet = Set(syncState.cleared).subtracting(activeSet)
                let extraMatching = matchingDeliveredIdentifiers(in: remaining, targets: clearedSet)
                toRemove.formUnion(extraMatching)
                if let model, model.loadedOnce {
                    updateBadge(model.topLevelUnreadCount, force: true)
                } else if let unread = syncState.unreadCount {
                    updateBadge(unread, force: true)
                }
            }

            if !toRemove.isEmpty {
                center.removeDeliveredNotifications(withIdentifiers: Array(toRemove))
            }
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let payload = NotificationPayload.parse(
            notification.request.content.userInfo,
            fallbackTitle: notification.request.content.title
        )
        return await MainActor.run {
            self.presentationOptions(for: payload)
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let actionID = response.actionIdentifier
        let userText = (response as? UNTextInputNotificationResponse)?.userText
        let payload = NotificationPayload.parse(
            response.notification.request.content.userInfo,
            fallbackTitle: response.notification.request.content.title
        )
        let requestIdentifier = response.notification.request.identifier
        await MainActor.run {
            self.dispatchNotificationResponse(
                actionID: actionID,
                userText: userText,
                payload: payload,
                notificationIdentifier: requestIdentifier
            )
        }
    }

    private func presentationOptions(for payload: NotificationPayload) -> UNNotificationPresentationOptions {
        if payload.kind == "local_error" {
            return [.banner, .list, .sound]
        }
        invalidateBadgeCache()
        guard let sid = payload.sessionID, !sid.isEmpty else {
            return [.banner, .list, .sound]
        }
        if isFrontmostForSuppression, isCurrentlyViewing(sessionID: sid, workerID: payload.workerID) {
            model?.markRead(sid, force: true)
            model?.syncBadge(force: true)
            clearDelivered(sessionID: sid)
            return []
        }
        return [.banner, .list, .sound]
    }

    private var isFrontmostForSuppression: Bool {
        guard sceneActive, !screenLocked else { return false }
#if targetEnvironment(macCatalyst)
        return macAppActive && Self.hasActiveMacWindow()
#else
        return UIApplication.shared.applicationState == .active
#endif
    }

    private func isCurrentlyViewing(sessionID: String, workerID: String?) -> Bool {
        guard let model else { return false }
        if let workerID, !workerID.isEmpty, workerID != sessionID {
            return model.visibleSessionIDs.contains(workerID)
        }
        return model.visibleSessionIDs.contains(sessionID) || activeSessionID == sessionID
    }

    private func dispatchNotificationResponse(
        actionID: String,
        userText: String?,
        payload: NotificationPayload,
        notificationIdentifier: String
    ) {
        guard let sessionID = payload.sessionID, !sessionID.isEmpty else { return }
        invalidateBadgeCache()
        var clearIDs: Set<String> = [sessionID]
        if let wid = payload.workerID, !wid.isEmpty {
            clearIDs.insert(wid)
        }

        switch actionID {
        case NotificationConstants.replyAction:
            let trimmed = (userText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            Task {
                await handleBackgroundReply(text: trimmed, payload: payload, notificationIdentifier: notificationIdentifier)
            }

        case NotificationConstants.markReadAction:
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [notificationIdentifier])
            clearDelivered(sessionIDs: clearIDs)
            Task {
                await handleBackgroundMarkRead(sessionID: sessionID)
            }

        case UNNotificationDismissActionIdentifier:
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [notificationIdentifier])
            clearDelivered(sessionIDs: clearIDs)
            Task {
                await handleBackgroundDismiss(sessionID: sessionID)
            }

        case UNNotificationDefaultActionIdentifier:
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [notificationIdentifier])
            clearDelivered(sessionIDs: clearIDs)
            pendingRoute = NotificationRoute(
                sessionID: sessionID,
                workerID: payload.workerID,
                requestID: payload.requestID
            )
            recordInteraction()
            activateAppWindowIfNeeded()
            if model == nil || UIApplication.shared.applicationState != .active {
                Task {
                    await handleBackgroundMarkRead(sessionID: sessionID)
                }
            }

        default:
            break
        }
    }

    private func handleBackgroundReply(
        text: String,
        payload: NotificationPayload,
        notificationIdentifier: String
    ) async {
        guard let sessionID = payload.sessionID, !sessionID.isEmpty else { return }
        let targetSession = (payload.workerID?.isEmpty == false) ? payload.workerID! : sessionID
        let bgID = beginBackgroundTask(name: "swarm-notification-reply")
        defer { endBackgroundTask(bgID) }

        do {
            if let requestID = payload.requestID, !requestID.isEmpty {
                try await API.answerBackgroundQuestion(
                    requestID,
                    sessionID: targetSession,
                    text: text,
                    answerKey: payload.answerKey
                )
            } else {
                try await API.sendBackgroundMessage(targetSession, text: text)
            }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [notificationIdentifier])
            clearDelivered(sessionID: sessionID)
            await markReadAfterBackgroundAction(sessionID: sessionID)
        } catch APIError.status(404, _) where payload.requestID != nil {
            // Question expired: preserve typed answer as draft and open the conversation.
            saveFailedReplyDraft(sessionID: targetSession, text: text)
            pendingRoute = NotificationRoute(sessionID: sessionID, workerID: payload.workerID, requestID: nil)
            if UIApplication.shared.applicationState == .active {
                activateAppWindowIfNeeded()
            } else {
                await postLocalReplyFailure(
                    title: payload.title ?? "Agentix",
                    subtitle: "Question expired",
                    body: text,
                    sessionID: sessionID,
                    workerID: payload.workerID
                )
            }
        } catch {
            NSLog("SWARM background reply failed: %@", "\(error)")
            saveFailedReplyDraft(sessionID: targetSession, text: text)
            await postLocalReplyFailure(
                title: payload.title ?? "Agentix",
                subtitle: "Reply not sent",
                body: text,
                sessionID: sessionID,
                workerID: payload.workerID
            )
        }
    }

    private func handleBackgroundMarkRead(sessionID: String) async {
        let bgID = beginBackgroundTask(name: "swarm-notification-read")
        defer { endBackgroundTask(bgID) }
        await markReadAfterBackgroundAction(sessionID: sessionID)
    }

    private func handleBackgroundDismiss(sessionID: String) async {
        let bgID = beginBackgroundTask(name: "swarm-notification-dismiss")
        defer { endBackgroundTask(bgID) }
        try? await Self.postBackgroundDismiss(sessionID: sessionID, deviceID: Self.deviceID)
    }

    private func markReadAfterBackgroundAction(sessionID: String) async {
        if let model {
            model.markRead(sessionID, force: true)
            if UIApplication.shared.applicationState == .active {
                return
            }
        }
        try? await API.markBackgroundRead(sessionID, deviceID: Self.deviceID)
    }

    nonisolated private static func buildNotificationRequest(
        path: String,
        method: String = "GET",
        body: [String: Any]? = nil,
        timeout: TimeInterval = 15
    ) throws -> URLRequest {
        try API.makeRequest(base: API.configuredBase, token: API.configuredToken, path, method: method,
                            body: try body.map { try JSONSerialization.data(withJSONObject: $0) }, timeout: timeout)
    }

    nonisolated private static func postBackgroundDismiss(sessionID: String, deviceID: String) async throws {
        let encoded = sessionID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionID
        var body: [String: Any] = [:]
        if !deviceID.isEmpty {
            body["device_id"] = deviceID
        }
        let req = try buildNotificationRequest(
            path: "/v1/sessions/\(encoded)/notifications/dismiss",
            method: "POST",
            body: body,
            timeout: 15
        )
        let (_, response) = try await notificationSyncSession.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw APIError.status(http.statusCode, "")
        }
    }

    nonisolated private static func fetchNotificationSyncState() async -> NotificationSyncState? {
        guard let req = try? buildNotificationRequest(path: "/v1/notifications/state", method: "GET", timeout: 10) else {
            return nil
        }
        guard let (data, response) = try? await notificationSyncSession.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(NotificationSyncState.self, from: data)
    }

    private func saveFailedReplyDraft(sessionID: String, text: String) {
        var stored = UserDefaults.standard.dictionary(forKey: NotificationConstants.pendingDraftsKey) as? [String: String] ?? [:]
        stored[sessionID] = text
        UserDefaults.standard.set(stored, forKey: NotificationConstants.pendingDraftsKey)
        model?.consumePendingNotificationDrafts()
    }

    private func postLocalReplyFailure(
        title: String,
        subtitle: String,
        body: String,
        sessionID: String,
        workerID: String?
    ) async {
        let content = UNMutableNotificationContent()
        content.title = title.isEmpty ? "Agentix" : title
        content.subtitle = subtitle
        content.body = body
        content.sound = .default
        content.threadIdentifier = sessionID
        var info: [String: Any] = [
            "kind": "local_error",
            "session_id": sessionID,
        ]
        if let workerID, !workerID.isEmpty {
            info["worker_id"] = workerID
        }
        content.userInfo = info
        let req = UNNotificationRequest(
            identifier: "reply-failed-\(sessionID)-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        try? await UNUserNotificationCenter.current().add(req)
    }

    // MARK: Presence manager (anti-disturbance lease)

    func updateScenePhase(_ phase: ScenePhase) {
        let active = (phase == .active)
        if active {
            lastInteractionAt = Date()
            isIdle = false
        }
        sceneActive = active
        recomputePresence(immediate: true)
    }

    func updateActiveSession(_ sessionID: String?) {
        guard activeSessionID != sessionID else { return }
        activeSessionID = sessionID
        lastInteractionAt = Date()
        isIdle = false
        recomputePresence(immediate: true)
    }

    func recordInteraction() {
        lastInteractionAt = Date()
        if isIdle {
            isIdle = false
            recomputePresence(immediate: true)
        }
    }

    private func setMacAppActive(_ active: Bool) {
        guard macAppActive != active else { return }
        macAppActive = active
        if active {
            lastInteractionAt = Date()
            isIdle = false
        }
        recomputePresence(immediate: true)
    }

    private func setScreenLocked(_ locked: Bool) {
        guard screenLocked != locked else { return }
        screenLocked = locked
        if !locked {
            lastInteractionAt = Date()
            isIdle = false
        }
        recomputePresence(immediate: true)
    }

    private var computedActive: Bool {
        sceneActive && macAppActive && !screenLocked && !isIdle
    }

    private func recomputePresence(immediate: Bool) {
        let nextActive = computedActive
        if isAppActive != nextActive {
            isAppActive = nextActive
        }

        let nextSession = nextActive ? activeSessionID : nil
        let changed = (lastReportedActive != nextActive) || (lastReportedSession != nextSession)
        if immediate || changed {
            sendPresence(active: nextActive, sessionID: nextSession, useBackgroundTask: !nextActive)
        }

        if nextActive {
            ensureHeartbeatRunning()
        } else {
            presenceTask?.cancel()
            presenceTask = nil
        }
    }

    private func ensureHeartbeatRunning() {
        guard presenceTask == nil else { return }
        presenceTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                if Task.isCancelled { return }
                guard let self else { return }
                let idleFor = Date().timeIntervalSince(self.lastInteractionAt)
                if idleFor >= NotificationConstants.idleTimeoutSeconds {
                    self.isIdle = true
                    self.recomputePresence(immediate: true)
                    return
                }
                if self.computedActive,
                   Date().timeIntervalSince(self.lastPresenceSentAt) >= NotificationConstants.presenceHeartbeatSeconds {
                    self.sendPresence(active: true, sessionID: self.activeSessionID, useBackgroundTask: false)
                }
            }
        }
    }

    private func sendPresence(active: Bool, sessionID: String?, useBackgroundTask: Bool) {
        lastReportedActive = active
        lastReportedSession = sessionID
        lastPresenceSentAt = Date()
        let deviceID = Self.deviceID
        Task {
            let bgID = useBackgroundTask ? self.beginBackgroundTask(name: "swarm-presence-inactive") : .invalid
            defer { if bgID != .invalid { self.endBackgroundTask(bgID) } }
            do {
                if let model = self.model {
                    try await model.api.updatePresence(deviceID: deviceID, activeSession: sessionID, active: active)
                } else {
                    try await API.updateBackgroundPresence(deviceID: deviceID, activeSession: sessionID, active: active)
                }
            } catch {
                // Presence is best-effort and leases expire automatically on the server.
            }
        }
    }

    private func installActivityObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true

#if targetEnvironment(macCatalyst)
        macAppActive = Self.queryMacAppIsActive()
        let center = NotificationCenter.default
        appObservers.append(
            center.addObserver(forName: Notification.Name("NSApplicationDidBecomeActiveNotification"), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setMacAppActive(true) }
            }
        )
        appObservers.append(
            center.addObserver(forName: Notification.Name("NSApplicationDidResignActiveNotification"), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setMacAppActive(false) }
            }
        )
        if let cls = NSClassFromString("NSDistributedNotificationCenter") as? NSObject.Type,
           let dist = cls.perform(NSSelectorFromString("defaultCenter"))?.takeUnretainedValue() as? NotificationCenter {
            distributedObservers.append(
                dist.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.setScreenLocked(true) }
                }
            )
            distributedObservers.append(
                dist.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.setScreenLocked(false) }
                }
            )
        }
#endif
    }

    // MARK: Platform helpers

    private func beginBackgroundTask(name: String) -> UIBackgroundTaskIdentifier {
        var taskID: UIBackgroundTaskIdentifier = .invalid
        taskID = UIApplication.shared.beginBackgroundTask(withName: name) {
            if taskID != .invalid {
                UIApplication.shared.endBackgroundTask(taskID)
                taskID = .invalid
            }
        }
        return taskID
    }

    private func endBackgroundTask(_ id: UIBackgroundTaskIdentifier) {
        if id != .invalid {
            UIApplication.shared.endBackgroundTask(id)
        }
    }

    private func activateAppWindowIfNeeded() {
#if targetEnvironment(macCatalyst)
        if let app = MacApp.shared {
            let sel = NSSelectorFromString("activateIgnoringOtherApps:")
            if app.responds(to: sel), let cls: AnyClass = object_getClass(app),
               let method = class_getInstanceMethod(cls, sel) {
                typealias Activate = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
                unsafeBitCast(method_getImplementation(method), to: Activate.self)(app, sel, ObjCBool(true))
            }
        }
        let mainSession = UIApplication.shared.openSessions.first { session in
            let title = (session.scene as? UIWindowScene)?.title
            return title != "Settings"
        } ?? UIApplication.shared.openSessions.first
        if let mainSession {
            UIApplication.shared.requestSceneSessionActivation(mainSession, userActivity: nil, options: nil, errorHandler: nil)
        }
#endif
    }

#if targetEnvironment(macCatalyst)
    private static func queryMacAppIsActive() -> Bool {
        guard let app = MacApp.shared else {
            return true
        }
        let sel = NSSelectorFromString("isActive")
        guard app.responds(to: sel), let cls: AnyClass = object_getClass(app),
              let method = class_getInstanceMethod(cls, sel) else { return true }
        typealias Getter = @convention(c) (AnyObject, Selector) -> ObjCBool
        return unsafeBitCast(method_getImplementation(method), to: Getter.self)(app, sel).boolValue
    }

    private static func hasActiveMacWindow() -> Bool {
        guard let app = MacApp.shared else {
            return true
        }
        let keyWindow = app.value(forKey: "keyWindow")
        let mainWindow = app.value(forKey: "mainWindow")
        return keyWindow != nil || mainWindow != nil
    }
#endif
}
