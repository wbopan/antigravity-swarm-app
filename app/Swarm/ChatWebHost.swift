import Foundation
import ObjectiveC.runtime
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

// MARK: - Image normalization (for native PhotosPicker & FileImporter)

enum ImagePrep {
    static let maxAttachments = 8
    static let maxFileBytes = 8_000_000
    static let maxLongEdge: CGFloat = 1600
    static let jpegQuality: CGFloat = 0.8
    private static let pngKeepLimit = 2_000_000

    static func sniffMIME(_ data: Data) -> String? {
        guard data.count >= 12 else { return nil }
        let b = [UInt8](data.prefix(12))
        if b[0] == 0xFF, b[1] == 0xD8, b[2] == 0xFF { return "image/jpeg" }
        if b[0] == 0x89, b[1] == 0x50, b[2] == 0x4E, b[3] == 0x47 { return "image/png" }
        if b[0] == 0x47, b[1] == 0x49, b[2] == 0x46, b[3] == 0x38 { return "image/gif" }
        if b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46,
           b[8] == 0x57, b[9] == 0x45, b[10] == 0x42, b[11] == 0x50 { return "image/webp" }
        return nil
    }

    static func normalize(data: Data, name: String, mime: String) -> Attachment? {
        let effectiveMIME = mime.hasPrefix("image/") ? mime : (sniffMIME(data) ?? mime)
        if effectiveMIME.hasPrefix("image/") {
            guard let image = UIImage(data: data) else { return nil }
            let pixelW = image.size.width * image.scale
            let pixelH = image.size.height * image.scale
            guard pixelW > 0, pixelH > 0 else { return nil }

            let longEdge = max(pixelW, pixelH)
            let factor = longEdge > maxLongEdge ? (maxLongEdge / longEdge) : 1
            let target = CGSize(width: max(1, (pixelW * factor).rounded()), height: max(1, (pixelH * factor).rounded()))

            let keepAlpha = effectiveMIME == "image/png" && hasAlpha(image)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = !keepAlpha
            let rendered = UIGraphicsImageRenderer(size: target, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: target))
            }

            if keepAlpha, let png = rendered.pngData(), png.count <= pngKeepLimit {
                return Attachment(name: replaceExtension(name, with: "png"), mime: "image/png", data: png)
            }
            guard let jpeg = rendered.jpegData(compressionQuality: jpegQuality), jpeg.count <= maxFileBytes else { return nil }
            return Attachment(name: replaceExtension(name, with: "jpg"), mime: "image/jpeg", data: jpeg)
        }
        guard data.count <= maxFileBytes else { return nil }
        return Attachment(name: name, mime: effectiveMIME, data: data)
    }

    static func normalizeAsync(data: Data, name: String, mime: String) async -> Attachment? {
        await Task.detached(priority: .userInitiated) {
            normalize(data: data, name: name, mime: mime)
        }.value
    }

    private static func hasAlpha(_ image: UIImage) -> Bool {
        guard let alpha = image.cgImage?.alphaInfo else { return false }
        switch alpha {
        case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly: return true
        default: return false
        }
    }

    private static func replaceExtension(_ name: String, with ext: String) -> String {
        let base = (name as NSString).deletingPathExtension
        let stem = base.isEmpty ? "image" : base
        return "\(stem).\(ext)"
    }
}

@MainActor
enum ImageCounter {
    private static var next = 1
    static func nextName(prefix: String = "photo", ext: String = "jpg") -> String {
        defer { next += 1 }
        return "\(prefix)-\(next).\(ext)"
    }
}

// MARK: - Shared authenticated media & draft cache

/// Shared 64 MB memory cache for `swarm://api/...` and staged `swarm://draft/...` attachments.
/// Used by `ChatWebHost` (`WKURLSchemeHandler`), `AppModel.send`, and `MediaPreviewSheet`.
@MainActor
final class ChatMediaCache {
    static let shared = ChatMediaCache()

    struct CachedBytes {
        let data: Data
        let mime: String
    }

    private final class Box: NSObject {
        let data: Data
        let mime: String
        init(data: Data, mime: String) {
            self.data = data
            self.mime = mime
        }
    }

    private let bytesCache = NSCache<NSString, Box>()
    private var drafts: [String: Attachment] = [:]
    private var draftOrder: [String] = []
    private var inFlight: [String: Task<CachedBytes?, Never>] = [:]

    private init() {
        bytesCache.totalCostLimit = 64 * 1024 * 1024
        bytesCache.countLimit = 240
    }

    func storeRemote(_ data: Data, mime: String, for apiPath: String) {
        let key = Self.normalizeAPIPath(apiPath)
        bytesCache.setObject(Box(data: data, mime: mime), forKey: key as NSString, cost: data.count)
    }

    func cachedRemote(for apiPath: String) -> CachedBytes? {
        let key = Self.normalizeAPIPath(apiPath)
        guard let box = bytesCache.object(forKey: key as NSString) else { return nil }
        return CachedBytes(data: box.data, mime: box.mime)
    }

    @discardableResult
    func saveDraft(_ attachment: Attachment, key customKey: String? = nil) -> String {
        let id = customKey ?? attachment.id.uuidString
        drafts[id] = attachment
        draftOrder.removeAll { $0 == id }
        draftOrder.append(id)
        if draftOrder.count > 120 {
            let evict = draftOrder.removeFirst()
            drafts.removeValue(forKey: evict)
        }
        return id
    }

    func draft(_ id: String) -> Attachment? {
        drafts[id]
    }

    func fetchRemote(apiPath: String, api: API) async -> CachedBytes? {
        let key = Self.normalizeAPIPath(apiPath)
        if let hit = cachedRemote(for: key) { return hit }
        if let running = inFlight[key] { return await running.value }

        let task = Task<CachedBytes?, Never> {
            defer { inFlight[key] = nil }
            guard let data = try? await api.data(key) else { return nil }
            let mime = ImagePrep.sniffMIME(data) ?? Self.mimeFromPath(key)
            storeRemote(data, mime: mime, for: key)
            return CachedBytes(data: data, mime: mime)
        }
        inFlight[key] = task
        return await task.value
    }

    /// Loads image data for any URL scheme surfaced by the WebView (`swarm://api/...`, `swarm://draft/...`, `data:...`, `/v1/...`).
    func loadImageData(for urlString: String, api: API) async -> Data? {
        if urlString.hasPrefix("swarm://draft/") {
            let id = String(urlString.dropFirst("swarm://draft/".count))
            return draft(id)?.data
        }
        if urlString.hasPrefix("swarm://api/") {
            let path = "/" + String(urlString.dropFirst("swarm://api/".count))
            return await fetchRemote(apiPath: path, api: api)?.data
        }
        if urlString.hasPrefix("/v1/") {
            return await fetchRemote(apiPath: urlString, api: api)?.data
        }
        if urlString.hasPrefix("data:"), let comma = urlString.firstIndex(of: ",") {
            let payload = String(urlString[urlString.index(after: comma)...])
            return Data(base64Encoded: payload, options: .ignoreUnknownCharacters)
        }
        return nil
    }

    static func normalizeAPIPath(_ path: String) -> String {
        path.hasPrefix("/") ? path : "/" + path
    }

    static func mimeFromPath(_ path: String) -> String {
        let clean = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        let ext = (clean as NSString).pathExtension.lowercased()
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        default:
            return UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        }
    }
}

// MARK: - JS -> Swift actions

struct IncomingAttachment: Sendable {
    var id: String?
    var name: String
    var mime: String
    var dataBase64: String?

    @MainActor
    func resolve() -> Attachment? {
        if let id, let staged = ChatMediaCache.shared.draft(id) {
            return staged
        }
        guard var b64 = dataBase64, !b64.isEmpty else { return nil }
        if let comma = b64.firstIndex(of: ","), b64.hasPrefix("data:") {
            b64 = String(b64[b64.index(after: comma)...])
        }
        guard let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else { return nil }
        return Attachment(name: name.isEmpty ? "image.jpg" : name, mime: mime.isEmpty ? "application/octet-stream" : mime, data: data)
    }
}

enum WebAction: Sendable {
    case send(text: String, mode: String, attachments: [IncomingAttachment])
    case createSession(mode: String, folder: String, model: String?, text: String, attachments: [IncomingAttachment])
    case stop
    case retry(itemId: String)
    case discard(itemId: String)
    case loadOlder
    case setModel(model: String)
    case setMode(mode: String)
    case setFolder(folder: String)
    case openSession(sessionId: String)
    case answer(questionId: String, value: String)
    case openStep(itemId: String)
    case openMember(sessionId: String)
    case clearTarget
    case pickPhotos
    case pickFiles
    case previewImage(urls: [String], index: Int)
    case draftChanged(sessionId: String, text: String)
    case copyText(text: String)
}

// MARK: - WKWebView subclass (transparent + Liquid Glass + clean iOS keyboard)

final class SwarmWebView: WKWebView {
    /// True when the user has a non-empty text selection inside a chat message (synced from JS).
    var canReplySelection = false
    /// Invoked when the user picks "Reply" from the native iOS edit menu or Mac Catalyst context menu.
    var onReplySelection: (() -> Void)?

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .context else { return }
        let reply = UICommand(
            title: "Reply",
            image: Sym.image("reply", size: 16),
            action: #selector(replySelection(_:))
        )
        let menu = UIMenu(
            title: "",
            image: nil,
            identifier: UIMenu.Identifier("swarm.reply"),
            options: .displayInline,
            children: [reply]
        )
        builder.insertSibling(menu, beforeMenu: .standardEdit)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(replySelection(_:)) {
            return canReplySelection
        }
        return super.canPerformAction(action, withSender: sender)
    }

    @objc private func replySelection(_ sender: Any?) {
        onReplySelection?()
    }

#if !targetEnvironment(macCatalyst)
    override var inputAccessoryView: UIView? { nil }

    /// Removes WebKit's web-form toolbar (< > Done) from the inner `WKContentView` without using private selectors.
    func suppressFormAccessoryBar() {
        guard let contentView = scrollView.subviews.first(where: {
            String(describing: type(of: $0)).hasPrefix("WKContent")
        }) else { return }

        guard let originalClass = object_getClass(contentView) else { return }
        let originalName = String(cString: class_getName(originalClass))
        let suffix = "_SwarmNoAccessory"
        if originalName.hasSuffix(suffix) { return }

        let targetName = originalName + suffix
        let targetClass: AnyClass
        if let existing = objc_getClass(targetName) as? AnyClass {
            targetClass = existing
        } else {
            guard let allocated = objc_allocateClassPair(originalClass, targetName, 0) else { return }
            let block: @convention(block) (AnyObject) -> AnyObject? = { _ in nil }
            let imp = imp_implementationWithBlock(block)
            class_addMethod(allocated, #selector(getter: UIResponder.inputAccessoryView), imp, "@@:")
            objc_registerClassPair(allocated)
            targetClass = allocated
        }
        object_setClass(contentView, targetClass)
    }
#endif
}

// MARK: - ChatWebHost

/// Owns one transparent `WKWebView` serving `Swarm/Web/` at `swarm://app/` and authenticated
/// media at `swarm://api/` + `swarm://draft/`. Kept alive on `Nav.rootHost` for instant root chat
/// switches, while pushed worker conversations get their own isolated instance.
@MainActor
final class ChatWebHost {
    let webView: SwarmWebView
    var apiProvider: (() -> API)?
    var onAction: ((WebAction) -> Void)?

    private let bridge = Bridge()
    private var ready = false
    var isReady: Bool { ready }
    private var latestBootstrap: [String: Any]?
    private var queuedMessages: [[String: Any]] = []

    // Coalesced patch queue (24 ms throttle window)
    private var pendingPatchSession: String?
    private var pendingPatchFields: [String: Any] = [:]
    private var pendingUpsertOrder: [String] = []
    private var pendingUpsertByID: [String: [String: Any]] = [:]
    private var pendingRemove = Set<String>()
    private var patchTask: Task<Void, Never>?

    /// Transcript display options, set in a conversation's details and shared by every web view.
    static let displayDefaults: [String: Any] = ["showEvents": false, "hideThinking": true]
    private static var display: [String: Bool] {
        let d = UserDefaults.standard
        return ["showEvents": d.bool(forKey: "showEvents"), "hideThinking": d.bool(forKey: "hideThinking")]
    }
    private var sentDisplay: [String: Bool] = [:]
    private var defaultsObserver: NSObjectProtocol?

    init() {
        UserDefaults.standard.register(defaults: Self.displayDefaults)
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(bridge, forURLScheme: "swarm")
        config.userContentController.add(bridge, name: "swarm")
        Self.enableSystemAppearance(config.preferences)

        webView = SwarmWebView(frame: .zero, configuration: config)
        webView.allowsLinkPreview = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.underPageBackgroundColor = .clear

        let scroll = webView.scrollView
        scroll.backgroundColor = .clear
        scroll.keyboardDismissMode = .interactive
        // The page lays out its own safe areas with env(safe-area-inset-*). Automatic adjustment added them a
        // second time as scroll insets, so even an empty page scrolled and the fixed composer rode up with it.
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.bouncesHorizontally = false
        scroll.alwaysBounceHorizontal = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 1
        scroll.bouncesZoom = false

#if !targetEnvironment(macCatalyst)
        webView.suppressFormAccessoryBar()
#endif

        webView.navigationDelegate = bridge
        webView.onReplySelection = { [weak self] in
            self?.sendCommand("replySelection")
        }
        bridge.host = self
        webView.load(URLRequest(url: URL(string: "swarm://app/index.html")!))
    }

    deinit {
        patchTask?.cancel()
    }

    // MARK: Swift -> JS messages

    func setSession(sessionId: String, title: String, state: String, working: Bool,
                    loading: Bool, placeholder: String,
                    question: Question?, error: String?, readOnly: Bool, isWorker: Bool,
                    model: String?, models: [ModelInfo], target: Member?,
                    items: [Item], members: [Member], hasOlder: Bool, draft: String) {
        clearPendingPatch()
        webView.canReplySelection = false
        var payload: [String: Any] = [
            "type": "setSession",
            "sessionId": sessionId,
            "title": title,
            "state": state,
            "working": working,
            "loading": loading,
            "placeholder": placeholder,
            "question": question.map(Self.serializeQuestion) ?? NSNull(),
            "error": error ?? NSNull(),
            "readOnly": readOnly,
            "isWorker": isWorker,
            "model": model ?? "",
            "models": models.map { ["id": $0.id, "name": $0.label] },
            "target": target.map(Self.serializeTarget) ?? NSNull(),
            "items": items.map(Self.serializeItem),
            "members": members.map(Self.serializeMember),
            "hasOlder": hasOlder,
            "draft": draft,
        ]
        if let target { payload["target"] = Self.serializeTarget(target) }
        latestBootstrap = payload
        if ready { deliver(payload) }
    }

    func setHome(mode: String, folders: [Folder], selectedFolder: String?,
                 model: String?, models: [ModelInfo], active: [SessionSummary],
                 sending: Bool, error: String?) {
        clearPendingPatch()
        webView.canReplySelection = false
        let payload: [String: Any] = [
            "type": "setHome",
            "mode": mode,
            "folders": folders.map(\.path),
            "folderItems": folders.map { ["path": $0.path, "name": $0.name] },
            "selectedFolder": selectedFolder ?? "",
            "model": model ?? "",
            "models": models.map { ["id": $0.id, "name": $0.label] },
            "active": active.map { s in
                [
                    "id": s.id,
                    "title": plain(s.title),
                    "preview": plain(s.preview),
                    "working": s.working,
                    "waitingOnYou": s.waitingOnYou,
                    "updated": s.updated,
                ] as [String: Any]
            },
            "sending": sending,
            "error": error ?? NSNull(),
        ]
        latestBootstrap = payload
        if ready { deliver(payload) }
    }

    func enqueuePatch(sessionId: String, fields: [String: Any] = [:], upsert: [Item] = [], remove: [String] = []) {
        guard ready else { return }
        if pendingPatchSession != nil, pendingPatchSession != sessionId {
            clearPendingPatch()
        }
        pendingPatchSession = sessionId
        for (k, v) in fields { pendingPatchFields[k] = v }

        for id in remove {
            pendingRemove.insert(id)
            if pendingUpsertByID.removeValue(forKey: id) != nil {
                pendingUpsertOrder.removeAll { $0 == id }
            }
        }
        for item in upsert {
            pendingRemove.remove(item.id)
            if pendingUpsertByID[item.id] == nil {
                pendingUpsertOrder.append(item.id)
            }
            pendingUpsertByID[item.id] = Self.serializeItem(item)
        }

        guard patchTask == nil else { return }
        patchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(24))
            guard !Task.isCancelled else { return }
            self?.flushPatch()
        }
    }

    func appendAttachments(_ attachments: [(id: String, attachment: Attachment)]) {
        guard !attachments.isEmpty else { return }
        let list: [[String: Any]] = attachments.map { entry in
            [
                "id": entry.id,
                "name": entry.attachment.name,
                "mime": entry.attachment.mime,
                "previewUrl": "swarm://draft/\(entry.id)",
                "isImage": entry.attachment.isImage,
                "size": entry.attachment.data.count,
            ]
        }
        sendOrQueue(["type": "appendAttachments", "attachments": list])
    }

    func sendCommand(_ name: String, payload: Any? = nil) {
        var msg: [String: Any] = ["type": "command", "name": name]
        if let payload { msg["payload"] = payload }
        sendOrQueue(msg)
    }

    func sendInset(top: Double? = nil, bottom: Double? = nil) {
        var msg: [String: Any] = ["type": "inset"]
        if let top { msg["top"] = top }
        if let bottom { msg["bottom"] = bottom }
        sendOrQueue(msg)
    }

    // MARK: Internal delivery & lifecycle

    private func sendOrQueue(_ msg: [String: Any]) {
        if ready {
            deliver(msg)
        } else {
            queuedMessages.append(msg)
        }
    }

    private func clearPendingPatch() {
        patchTask?.cancel()
        patchTask = nil
        pendingPatchSession = nil
        pendingPatchFields.removeAll()
        pendingUpsertOrder.removeAll()
        pendingUpsertByID.removeAll()
        pendingRemove.removeAll()
    }

    private func flushPatch() {
        patchTask = nil
        guard let sessionId = pendingPatchSession else { return }
        var msg = pendingPatchFields
        msg["type"] = "patch"
        msg["sessionId"] = sessionId
        if !pendingUpsertOrder.isEmpty {
            msg["upsert"] = pendingUpsertOrder.compactMap { pendingUpsertByID[$0] }
        }
        if !pendingRemove.isEmpty {
            msg["remove"] = Array(pendingRemove)
        }
        pendingPatchSession = nil
        pendingPatchFields.removeAll()
        pendingUpsertOrder.removeAll()
        pendingUpsertByID.removeAll()
        pendingRemove.removeAll()
        deliver(msg)
    }

    private func deliver(_ payload: [String: Any]) {
        webView.callAsyncJavaScript(
            "window.SwarmChat?.receive(msg)",
            arguments: ["msg": payload],
            in: nil,
            in: .page,
            completionHandler: nil
        )
    }

    fileprivate func handleReady() {
        ready = true
#if targetEnvironment(macCatalyst)
        let platform = "mac"
#else
        let platform = "ios"
#endif
        sentDisplay = Self.display
        deliver(["type": "init", "platform": platform, "display": sentDisplay])
        defaultsObserver = defaultsObserver ?? NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncDisplay() }
        }
        if let latestBootstrap { deliver(latestBootstrap) }
        if !queuedMessages.isEmpty {
            let pending = queuedMessages
            queuedMessages.removeAll()
            for msg in pending { deliver(msg) }
        }
    }

    private func syncDisplay() {
        let d = Self.display
        guard ready, d != sentDisplay else { return }
        sentDisplay = d
        deliver(["type": "display", "display": d])
    }

    fileprivate func didFinishNavigation() {
#if !targetEnvironment(macCatalyst)
        webView.suppressFormAccessoryBar()
#endif
    }

    fileprivate func handleJSMessage(_ body: [String: Any]) {
        guard let action = body["action"] as? String else { return }
        switch action {
        case "ready":
            handleReady()
        case "send":
            let text = (body["text"] as? String) ?? ""
            let mode = (body["mode"] as? String) ?? "steer"
            let rawAtts = (body["attachments"] as? [[String: Any]]) ?? []
            onAction?(.send(text: text, mode: mode, attachments: Self.parseAttachments(rawAtts)))
        case "createSession":
            let mode = (body["mode"] as? String) ?? "chat"
            let folder = (body["folder"] as? String) ?? ""
            let model = body["model"] as? String
            let text = (body["text"] as? String) ?? ""
            let rawAtts = (body["attachments"] as? [[String: Any]]) ?? []
            onAction?(.createSession(mode: mode, folder: folder, model: model, text: text, attachments: Self.parseAttachments(rawAtts)))
        case "stop":
            onAction?(.stop)
        case "retry":
            if let id = body["itemId"] as? String { onAction?(.retry(itemId: id)) }
        case "discard":
            if let id = body["itemId"] as? String { onAction?(.discard(itemId: id)) }
        case "loadOlder":
            onAction?(.loadOlder)
        case "setModel":
            if let m = body["model"] as? String { onAction?(.setModel(model: m)) }
        case "setMode":
            if let m = body["mode"] as? String { onAction?(.setMode(mode: m)) }
        case "setFolder":
            if let f = body["folder"] as? String { onAction?(.setFolder(folder: f)) }
        case "openSession":
            if let sid = body["sessionId"] as? String { onAction?(.openSession(sessionId: sid)) }
        case "answer":
            if let qid = body["questionId"] as? String, let val = body["value"] as? String {
                onAction?(.answer(questionId: qid, value: val))
            }
        case "openStep":
            if let id = body["itemId"] as? String { onAction?(.openStep(itemId: id)) }
        case "openMember":
            if let sid = body["sessionId"] as? String { onAction?(.openMember(sessionId: sid)) }
        case "clearTarget":
            onAction?(.clearTarget)
        case "pickPhotos":
            onAction?(.pickPhotos)
        case "pickFiles":
            onAction?(.pickFiles)
        case "previewImage":
            let urls = (body["urls"] as? [String]) ?? []
            let idx = (body["index"] as? Int) ?? 0
            if !urls.isEmpty { onAction?(.previewImage(urls: urls, index: idx)) }
        case "draftChanged":
            let sid = (body["sessionId"] as? String) ?? ""
            let text = (body["text"] as? String) ?? ""
            onAction?(.draftChanged(sessionId: sid, text: text))
        case "copyText":
            if let text = body["text"] as? String { onAction?(.copyText(text: text)) }
        case "telemetry":
            if let events = body["events"] as? [[String: Any]] { Telemetry.shared.add(events) }
        case "selectionState":
            webView.canReplySelection = (body["canReply"] as? Bool) ?? false
        default:
            break
        }
    }

    private static func parseAttachments(_ raw: [[String: Any]]) -> [IncomingAttachment] {
        raw.map { d in
            IncomingAttachment(
                id: d["id"] as? String,
                name: (d["name"] as? String) ?? "image.jpg",
                mime: (d["mime"] as? String) ?? "application/octet-stream",
                dataBase64: (d["dataBase64"] as? String) ?? (d["data"] as? String)
            )
        }
    }

    // MARK: Serialization

    static func rewriteMediaURL(_ raw: String) -> String {
        if raw.hasPrefix("swarm://") || raw.hasPrefix("data:") { return raw }
        if raw.hasPrefix("/") { return "swarm://api" + raw }
        return "swarm://api/" + raw
    }

    static func serializeQuestion(_ q: Question) -> [String: Any] {
        [
            "id": q.id,
            "title": q.title,
            "options": q.options.map { ["id": $0.id ?? "", "name": $0.name ?? "Option"] },
        ]
    }

    static func serializeTarget(_ m: Member) -> [String: Any] {
        [
            "id": m.conversation ?? m.id,
            "name": m.name,
            "color": Color.metroHex(m.name),
        ]
    }

    static func serializeMember(_ m: Member) -> [String: Any] {
        var out: [String: Any] = [
            "id": m.id,
            "name": m.name,
            "state": m.state,
            "color": Color.metroHex(m.name),
        ]
        if let role = m.role { out["role"] = role }
        if let conv = m.conversation { out["conversation"] = conv }
        if let activity = m.activity { out["activity"] = activity }
        if let last = m.lastPost {
            var post: [String: Any] = ["seq": last.seq, "text": last.text]
            if let time = last.time { post["time"] = time }
            if let kind = last.kind { post["kind"] = kind }
            out["lastPost"] = post
        }
        if let updated = m.updated { out["updated"] = updated }
        return out
    }

    static func serializeItem(_ item: Item) -> [String: Any] {
        let role: String
        switch item.kind {
        case "user": role = "user"
        case "agent": role = "assistant"
        case "tool", "thought": role = "tool"
        default: role = "system"
        }

        let status: String
        if let local = item.local {
            status = local
        } else if item.queued == true {
            status = "queued"
        } else if let ts = item.tool?.status, !ts.isEmpty {
            status = ts
        } else if item.live == true {
            status = "sent"
        } else {
            status = "done"
        }

        let bodyText: String
        switch item.kind {
        case "inbox": bodyText = StepText.inbox(item.body)
        case "note": bodyText = StepText.note(item.body)
        default: bodyText = item.body
        }

        var out: [String: Any] = [
            "id": item.id,
            "ord": item.ord,
            "kind": item.kind,
            "role": role,
            "text": bodyText,
            "live": item.live ?? false,
            "queued": item.queued ?? false,
            "status": status,
        ]
        if let ts = item.ts { out["ts"] = ts }
        if let local = item.local { out["local"] = local }
        if let sender = item.sender { out["sender"] = sender }

        if item.isStep {
            out["title"] = StepText.phrase(item)
            out["detail"] = StepText.summary(item)
            out["icon"] = StepText.icon(item)
            out["waits"] = StepText.waits(item)
        }
        if let t = item.tool {
            if let m = t.member, !m.isEmpty { out["member"] = m }
            var toolDict: [String: Any] = ["running": t.running]
            if let v = t.name { toolDict["name"] = v }
            if let v = t.status { toolDict["status"] = v }
            if let v = t.verb { toolDict["verb"] = v }
            if let v = t.icon { toolDict["icon"] = v }
            if let v = t.summary { toolDict["summary"] = v }
            if let v = t.member { toolDict["member"] = v }
            out["tool"] = toolDict
        }
        if let atts = item.attachments, !atts.isEmpty {
            out["attachments"] = atts
        }
        if let media = item.media, !media.isEmpty {
            out["media"] = media.map { m -> [String: Any] in
                var md: [String: Any] = [
                    "id": m.id,
                    "name": m.name,
                    "mime": m.mime,
                    "url": Self.rewriteMediaURL(m.url),
                ]
                if let thumb = m.thumbUrl {
                    md["thumbUrl"] = Self.rewriteMediaURL(thumb)
                }
                return md
            }
        }
        return out
    }

    // MARK: Private WebKit Liquid Glass switch 

    /// Enables `-apple-visual-effect: -apple-system-glass-material` inside WKWebView.
    private static func enableSystemAppearance(_ preferences: WKPreferences) {
        let selector = NSSelectorFromString("_setUseSystemAppearance:")
        guard preferences.responds(to: selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(preferences.method(for: selector), to: Setter.self)(preferences, selector, true)
    }

    // MARK: Local bundle resource serving

    fileprivate static var webRoot: URL? {
        Bundle.main.url(forResource: "Web", withExtension: nil)
    }

    fileprivate func localAppResource(for url: URL) -> (Data, String)? {
        guard let root = Self.webRoot?.standardizedFileURL else { return nil }
        let relative = url.path.isEmpty || url.path == "/" ? "/index.html" : url.path
        let file = root.appendingPathComponent(relative).standardizedFileURL
        guard file.path.hasPrefix(root.path + "/") || file.path == root.path,
              let data = try? Data(contentsOf: file) else { return nil }
        return (data, ChatMediaCache.mimeFromPath(file.path))
    }
}

// MARK: - WebKit delegate bridge (breaks WKUserContentController retain cycle)

@MainActor
private final class Bridge: NSObject, WKURLSchemeHandler, WKScriptMessageHandler, WKNavigationDelegate {
    weak var host: ChatWebHost?
    private var loading = Set<ObjectIdentifier>()

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        switch url.host {
        case "app":
            guard let (data, mime) = host?.localAppResource(for: url) else {
                Self.reply(task, url: url, status: 404, mime: "text/plain; charset=utf-8", data: Data("Not found".utf8))
                return
            }
            Self.reply(task, url: url, status: 200, mime: mime, data: data)

        case "draft":
            let id = String(url.path.dropFirst(url.path.hasPrefix("/") ? 1 : 0))
            guard !id.isEmpty, let draft = ChatMediaCache.shared.draft(id) else {
                Self.reply(task, url: url, status: 404, mime: "text/plain; charset=utf-8", data: Data("Not found".utf8))
                return
            }
            Self.reply(task, url: url, status: 200, mime: draft.mime, data: draft.data,
                       cacheControl: "private, max-age=3600")

        case "api":
            var apiPath = url.path(percentEncoded: true)
            if let query = url.query(percentEncoded: true), !query.isEmpty { apiPath += "?" + query }
            if let hit = ChatMediaCache.shared.cachedRemote(for: apiPath) {
                Self.reply(task, url: url, status: 200, mime: hit.mime, data: hit.data,
                           cacheControl: "private, max-age=86400, immutable")
                return
            }
            fetchAPI(apiPath, url: url, task: task)

        default:
            task.didFailWithError(URLError(.unsupportedURL))
        }
    }

    private func fetchAPI(_ apiPath: String, url: URL, task: any WKURLSchemeTask) {
        let key = ObjectIdentifier(task as AnyObject)
        loading.insert(key)
        guard let api = host?.apiProvider?() else {
            _ = loading.remove(key)
            Self.reply(task, url: url, status: 503, mime: "text/plain; charset=utf-8", data: Data("Unavailable".utf8))
            return
        }
        Task { @MainActor [weak self] in
            let fetched = await ChatMediaCache.shared.fetchRemote(apiPath: apiPath, api: api)
            guard let self, self.loading.remove(key) != nil else { return }
            if let fetched {
                Self.reply(task, url: url, status: 200, mime: fetched.mime, data: fetched.data,
                           cacheControl: "private, max-age=86400, immutable")
            } else {
                Self.reply(task, url: url, status: 404, mime: "text/plain; charset=utf-8", data: Data("Not found".utf8))
            }
        }
    }

    private static func reply(_ task: any WKURLSchemeTask, url: URL, status: Int, mime: String, data: Data,
                              cacheControl: String? = nil) {
        var headers: [String: String] = [
            "Content-Type": mime,
            "Content-Length": "\(data.count)",
        ]
        if let cacheControl { headers["Cache-Control"] = cacheControl }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        _ = loading.remove(ObjectIdentifier(task as AnyObject))
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        host?.handleJSMessage(body)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        host?.didFinishNavigation()
    }

    /// Allow internal `swarm://` loads; open external `http(s)://` links in the system browser.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else {
            decisionHandler(.cancel)
            return
        }
        if url.scheme == "swarm" {
            decisionHandler(.allow)
            return
        }
        if url.scheme == "http" || url.scheme == "https" {
            UIApplication.shared.open(url)
        }
        decisionHandler(.cancel)
    }
}

// MARK: - SwiftUI host wrapper

/// Per-mount container view that safely adopts a shared `WKWebView` without ever letting
/// an outgoing SwiftUI `UIViewRepresentable` teardown yank the webView out of a newer screen.
final class HostContainerView: UIView {
    weak var hostWebView: SwarmWebView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func attach(_ webView: SwarmWebView) {
        hostWebView = webView
        guard window != nil else { return }
        if webView.superview !== self {
            webView.removeFromSuperview()
            webView.translatesAutoresizingMaskIntoConstraints = true
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            webView.frame = bounds
            addSubview(webView)
        } else if webView.frame != bounds {
            webView.frame = bounds
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, let webView = hostWebView {
            attach(webView)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if window != nil, let webView = hostWebView {
            if webView.superview !== self {
                attach(webView)
            } else if webView.frame != bounds {
                webView.frame = bounds
            }
        }
    }
}

struct ChatWebView: UIViewRepresentable {
    let host: ChatWebHost

    func makeUIView(context: Context) -> HostContainerView {
        let container = HostContainerView()
        container.attach(host.webView)
        return container
    }

    func updateUIView(_ uiView: HostContainerView, context: Context) {
        uiView.attach(host.webView)
    }

    static func dismantleUIView(_ uiView: HostContainerView, coordinator: ()) {
        // Never remove `host.webView` if a newer container has already adopted it.
        uiView.hostWebView = nil
    }
}
