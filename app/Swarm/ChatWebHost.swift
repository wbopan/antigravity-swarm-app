import Foundation
#if !targetEnvironment(macCatalyst)
import GameController
#endif
import ObjectiveC.runtime
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit
import CryptoKit

/// Whether an external hardware keyboard is currently attached (always true on Mac Catalyst).
@MainActor
enum HardwareKeyboard {
    static var isConnected: Bool {
#if targetEnvironment(macCatalyst)
        true
#else
        GCKeyboard.coalesced != nil
#endif
    }
}

// MARK: - Image normalization (for native PhotosPicker & FileImporter)

enum ImagePrep {
    static let maxAttachments = 8
    static let maxFileBytes = 8_000_000
    static let maxLongEdge: CGFloat = 1600
    static let jpegQuality: CGFloat = 0.8
    private static let pngKeepLimit = 2_000_000

    /// Photos from the picker, normalized for sending, in the order they were picked.
    @MainActor static func photos(_ items: [PhotosPickerItem]) async -> [Attachment] {
        let selected = Array(items.prefix(maxAttachments))
        let names = selected.map { _ in ImageCounter.nextName(prefix: "photo", ext: "jpg") }
        let prepared: [(Int, Attachment)] = await withTaskGroup(of: (Int, Attachment)?.self) { group in
            for (idx, item) in selected.enumerated() {
                let name = names[idx]
                group.addTask {
                    guard let data = try? await item.loadTransferable(type: Data.self) else { return nil }
                    let mime = sniffMIME(data) ?? "image/jpeg"
                    guard let att = await normalizeAsync(data: data, name: name, mime: mime) else { return nil }
                    return (idx, att)
                }
            }
            var out: [(Int, Attachment)] = []
            for await result in group {
                if let result { out.append(result) }
            }
            return out
        }
        return prepared.sorted { $0.0 < $1.0 }.map(\.1)
    }

    /// Files from the importer, normalized for sending.
    @MainActor static func files(_ urls: [URL]) async -> [Attachment] {
        var out: [Attachment] = []
        for url in urls.prefix(maxAttachments) {
            let scoped = url.startAccessingSecurityScopedResource()
            let data = try? Data(contentsOf: url)
            if scoped { url.stopAccessingSecurityScopedResource() }
            guard let data else { continue }
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
                ?? sniffMIME(data) ?? "application/octet-stream"
            if let att = await normalizeAsync(data: data, name: url.lastPathComponent, mime: mime) {
                out.append(att)
            }
        }
        return out
    }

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
    private var draftBytes = 0
    private let maxDraftBytes = 32 * 1024 * 1024
    private var inFlight: [String: Task<CachedBytes?, Never>] = [:]
    private nonisolated(unsafe) var memoryWarningObserver: NSObjectProtocol?

    private init() {
        bytesCache.totalCostLimit = 64 * 1024 * 1024
        bytesCache.countLimit = 240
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
        bytesCache.removeAllObjects()
        removeDrafts(withPrefix: "local-")
        trimDrafts(maxCount: 16, maxBytes: 4 * 1024 * 1024)
    }

    func storeRemote(_ data: Data, mime: String, for apiPath: String) {
        let key = Self.normalizeAPIPath(apiPath)
        bytesCache.setObject(Box(data: data, mime: mime), forKey: key as NSString, cost: data.count)
    }

    /// Pictures in messages by the hash of their bytes (`MediaItem.key`), in memory and on disk, so a
    /// conversation opened again shows them at once. Your own pictures go in as you send them.
    nonisolated private static let diskDir: URL = {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("chat-media", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    nonisolated private static let diskMax = 300 * 1024 * 1024

    nonisolated static func key(of data: Data) -> String {
        SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func diskURL(_ key: String) -> URL? {
        guard key.count >= 8, key.allSatisfy({ $0.isHexDigit }) else { return nil }
        return diskDir.appendingPathComponent(key)
    }

    func keyed(_ key: String) -> CachedBytes? {
        if let box = bytesCache.object(forKey: "key:\(key)" as NSString) {
            return CachedBytes(data: box.data, mime: box.mime)
        }
        guard let file = Self.diskURL(key), let data = try? Data(contentsOf: file) else { return nil }
        let mime = ImagePrep.sniffMIME(data) ?? "image/heic"
        bytesCache.setObject(Box(data: data, mime: mime), forKey: "key:\(key)" as NSString, cost: data.count)
        return CachedBytes(data: data, mime: mime)
    }

    func storeKeyed(_ data: Data, mime: String, key: String) {
        guard let file = Self.diskURL(key) else { return }
        bytesCache.setObject(Box(data: data, mime: mime), forKey: "key:\(key)" as NSString, cost: data.count)
        Task.detached(priority: .utility) {
            if !FileManager.default.fileExists(atPath: file.path) { try? data.write(to: file, options: .atomic) }
        }
    }

    /// Keeps the disk cache under `diskMax`, oldest files out first; run once per launch.
    nonisolated static func trimDisk() {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? fm.contentsOfDirectory(at: diskDir, includingPropertiesForKeys: keys) else { return }
        var entries = files.compactMap { url -> (URL, Date, Int)? in
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return (url, v.contentModificationDate ?? .distantPast, v.fileSize ?? 0)
        }
        var total = entries.reduce(0) { $0 + $1.2 }
        guard total > diskMax else { return }
        entries.sort { $0.1 < $1.1 }
        for (url, _, size) in entries where total > diskMax * 3 / 4 {
            try? fm.removeItem(at: url)
            total -= size
        }
    }

    func cachedRemote(for apiPath: String) -> CachedBytes? {
        let key = Self.normalizeAPIPath(apiPath)
        guard let box = bytesCache.object(forKey: key as NSString) else { return nil }
        return CachedBytes(data: box.data, mime: box.mime)
    }

    @discardableResult
    func saveDraft(_ attachment: Attachment, key customKey: String? = nil) -> String {
        let id = customKey ?? attachment.id.uuidString
        if let old = drafts[id] {
            draftBytes -= old.data.count
        }
        drafts[id] = attachment
        draftBytes += attachment.data.count
        draftOrder.removeAll { $0 == id }
        draftOrder.append(id)
        trimDrafts(maxCount: 120, maxBytes: maxDraftBytes)
        return id
    }

    func removeDraft(_ id: String) {
        if let old = drafts.removeValue(forKey: id) {
            draftBytes = max(0, draftBytes - old.data.count)
        }
        draftOrder.removeAll { $0 == id }
    }

    func removeDrafts(_ ids: [String]) {
        for id in ids { removeDraft(id) }
    }

    func removeDrafts(withPrefix prefix: String) {
        let matched = draftOrder.filter { $0.hasPrefix(prefix) }
        removeDrafts(matched)
    }

    private func trimDrafts(maxCount: Int, maxBytes: Int) {
        while (draftOrder.count > maxCount || draftBytes > maxBytes) && draftOrder.count > 1 {
            let evict = draftOrder.removeFirst()
            if let old = drafts.removeValue(forKey: evict) {
                draftBytes = max(0, draftBytes - old.data.count)
            }
        }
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
        if urlString.hasPrefix("swarm://app/__api/") {
            let path = "/" + String(urlString.dropFirst("swarm://app/__api/".count))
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
        case "md", "markdown": return "text/markdown; charset=utf-8"
        case "txt": return "text/plain; charset=utf-8"
        case "pdf": return "application/pdf"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "woff2": return "font/woff2"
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

/// One engine on Home's model picker: its models and the one chosen for it.
struct HomeEngine {
    var mode: String
    var name: String
    var models: [ModelInfo]
    var model: String?
}

enum WebAction: Sendable {
    /// `targetId`: the member an "@name " tag at the start of the draft sends to (the tag is not in `text`).
    case send(text: String, mode: String, targetId: String?, attachments: [IncomingAttachment])
    case createSession(mode: String, folder: String, model: String?, text: String, attachments: [IncomingAttachment])
    case stop
    case retry(itemId: String)
    case discard(itemId: String)
    case loadOlder
    case setModel(model: String)
    case setMode(mode: String)
    case setFolder(folder: String)
    case openSession(sessionId: String)
    case answer(questionId: String, payload: String)
    case openStep(itemId: String)
    case openReasoning(fromId: String)
    case openBoardMessage(BoardMessage)
    case openMember(sessionId: String)
    case openLink(url: URL)
    case openArtifact(sessionId: String?, relPath: String, url: String?)
    case openSwarmPane(target: String?, seq: Int?, channel: String?)
    /// The swarm map's selected member changed (nil: none).
    case mapSelect(name: String?)
    case openReel(frameId: String?, seq: Int?)
    case openFileLink(path: String, lineStart: Int?, lineEnd: Int?, href: String?)
    case pickPhotos
    case pickFiles
    case previewImage(urls: [String], index: Int)
    case draftChanged(sessionId: String, text: String)
    case copyText(text: String)
    case showMarkdown(text: String)
    case retryLoad
}

// MARK: - WKWebView subclass (transparent + Liquid Glass + clean iOS keyboard)

final class SwarmWebView: WKWebView {
    /// True when the user has a non-empty text selection inside a chat message (synced from JS).
    var canReplySelection = false
    /// Invoked when the user picks "Reply" from the native iOS edit menu or Mac Catalyst context menu.
    var onReplySelection: (() -> Void)?
    /// The selected agent turn's own actions (Copy Message, View Markdown, steps), synced from JS with
    /// the selection and added to the same menu; a pick goes back to the page by id.
    var selectionActions: [(id: String, title: String, icon: String)] = []
    var onSelectionAction: ((String) -> Void)?
    /// True while a text field inside the page (the composer) has DOM focus (synced from JS).
    var isEditingText = false
    /// The container that shows this web view; see `HostContainerView`.
    weak var owner: HostContainerView?
    /// Invoked when this web view gains first responder or user interaction, for active-pane routing.
    var onInteraction: (() -> Void)?
    /// Invoked when `HostContainerView` attaches this web view to a window (used to lazily reload after WebContent termination).
    var onAttachToWindow: (() -> Void)?
#if !targetEnvironment(macCatalyst)
    /// Invoked when `HostContainerView` attaches to a window or changes bounds/safe-area insets.
    var onLayoutChange: (() -> Void)?
#endif

#if !targetEnvironment(macCatalyst)
    /// The bottom safe area the page sees (`env(safe-area-inset-bottom)`) is the window's, as far as
    /// this view reaches down to it. SwiftUI hands the views under a root that ignores the keyboard
    /// a bottom safe area of 0 while any keyboard is up, an external keyboard's shortcut bar included,
    /// so on the iPad the composer lost its 20 pt above the home indicator whenever it had focus and
    /// got it back on blur: it sank on focus and rose on blur (the user, build 357, app-bugs#5). A docked
    /// software keyboard shortens this view (`setKeyboardBottomInset`), which leaves no window inset
    /// below it, so the page's keyboard layout is unchanged.
    override var safeAreaInsets: UIEdgeInsets {
        var insets = super.safeAreaInsets
        guard let window else { return insets }
        let gap = window.bounds.maxY - convert(bounds, to: window).maxY
        insets.bottom = max(insets.bottom, window.safeAreaInsets.bottom - max(0, gap))
        return insets
    }
#endif

    /// WebKit keeps first responder on its inner content view, so check the whole subtree.
    var containsFirstResponder: Bool {
        func walk(_ v: UIView) -> Bool { v.isFirstResponder || v.subviews.contains(where: walk) }
        return walk(self)
    }

    @discardableResult
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onInteraction?() }
        return ok
    }

    /// A click or touch anywhere on the page (the transcript, not only the composer) picks this page for shortcuts.
    /// WebKit leaves first responder where it was on such a click, so it cannot tell which page was picked.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        if hit != nil, event?.type == .touches { onInteraction?() }
        return hit
    }

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .context else { return }
        let reply = UICommand(
            title: "Reply",
            image: UIImage(systemName: "arrowshape.turn.up.left"),
            action: #selector(replySelection(_:))
        )
        let menu = UIMenu(
            title: "",
            image: nil,
            identifier: UIMenu.Identifier("agentix.reply"),
            options: .displayInline,
            children: [reply]
        )
        builder.insertSibling(menu, beforeMenu: .standardEdit)
        guard canReplySelection, !selectionActions.isEmpty else { return }
        let turn = UIMenu(
            title: "",
            image: nil,
            identifier: UIMenu.Identifier("agentix.turn"),
            options: .displayInline,
            children: selectionActions.map {
                UICommand(title: $0.title, image: UIImage(systemName: $0.icon),
                          action: #selector(selectionAction(_:)), propertyList: $0.id)
            }
        )
        builder.insertSibling(turn, afterMenu: .standardEdit)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(replySelection(_:)) {
            return canReplySelection
        }
        if action == #selector(selectionAction(_:)) {
            return canReplySelection && !selectionActions.isEmpty
        }
        return super.canPerformAction(action, withSender: sender)
    }

    @objc private func replySelection(_ sender: Any?) {
        onReplySelection?()
    }

    @objc private func selectionAction(_ sender: Any?) {
        guard let id = (sender as? UICommand)?.propertyList as? String else { return }
        onSelectionAction?(id)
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
    /// The composer's `@` menu (`Mentions.complete`): the draft's conversation and the text after "@";
    /// a nil text asks for every agent's name (`Mentions.labels`).
    var mentionProvider: ((String?, String?) async -> Data)?
    var onAction: ((WebAction) -> Void)?
    /// Called when the WebContent process recovers after a termination and reaches `ready`.
    var onReloadReady: (() -> Void)?
    /// Called on user interaction inside this host so multi-pane shortcuts route to the active pane.
    var onInteraction: (() -> Void)? {
        didSet { webView.onInteraction = onInteraction }
    }

    private let bridge = Bridge()
    private let initialURL: URL
    private let hostMode: String?
    private var ready = false
    var isReady: Bool { ready }
    private var needsFullResync = false
    private var needsReloadOnAttach = false
    private var isHidden = false
    private var activeOwnerID: UUID?
    private var hasUserScriptIcons = false
    private var sentIcons = false
    private var latestBootstrap: [String: Any]?
    private var queuedMessages: [[String: Any]] = []
    private var currentTheme: String?

    // Coalesced patch queue (24 ms throttle window)
    private var pendingPatchSession: String?
    private var pendingPatchFields: [String: Any] = [:]
    private var pendingUpsertOrder: [String] = []
    private var pendingUpsertByID: [String: [String: Any]] = [:]
    private var pendingRemove = Set<String>()
    private var patchTask: Task<Void, Never>?

    /// Transcript display options, set in Settings > Display and shared by every web view.
    static let displayDefaults: [String: Any] = ["showEvents": false, "hideThinking": true, "hideRevive": false,
                                                  "showAgentMessages": false, "textScale": 1.0]
    private static var display: [String: Double] {
        let d = UserDefaults.standard
        return ["showEvents": d.bool(forKey: "showEvents") ? 1 : 0, "hideThinking": d.bool(forKey: "hideThinking") ? 1 : 0,
                "hideRevive": d.bool(forKey: "hideRevive") ? 1 : 0,
                "showAgentMessages": d.bool(forKey: "showAgentMessages") ? 1 : 0,
                "textScale": d.double(forKey: "textScale")]
    }
    private var sentDisplay: [String: Double] = [:]
    private nonisolated(unsafe) var defaultsObserver: NSObjectProtocol?
    private nonisolated(unsafe) var iconObserver: NSObjectProtocol?
#if !targetEnvironment(macCatalyst)
    private nonisolated(unsafe) var keyboardObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var hwKeyboardObservers: [NSObjectProtocol] = []
    private var keyboardVisible = false
    /// The scroll view's content height and offset when the keyboard last came up.
    private var scrollAtKeyboard: (height: CGFloat, offset: CGFloat)?
    private var lastKeyboardEndFrame: CGRect = .zero
    private var lastHardwareKeyboard = HardwareKeyboard.isConnected
    private var keyboardSettleTask: Task<Void, Never>?
    private var scrollOffsetObservation: NSKeyValueObservation?
    private var caretShowTask: Task<Void, Never>?
#endif

    init(initialURL: String = "swarm://app/index.html", mode: String? = nil) {
        self.initialURL = URL(string: initialURL) ?? URL(string: "swarm://app/index.html")!
        self.hostMode = mode
        UserDefaults.standard.register(defaults: Self.displayDefaults)
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(bridge, forURLScheme: "swarm")
        config.userContentController.add(bridge, name: "swarm")
        if let script = IconIndex.shared.webScript {
            config.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart,
                                                                    forMainFrameOnly: true))
            hasUserScriptIcons = true
            sentIcons = true
        }
        Self.enableSystemAppearance(config.preferences)
        if MotionProbe.enabled {
            config.userContentController.addUserScript(WKUserScript(source: MotionProbe.pageScript, injectionTime: .atDocumentEnd,
                                                                    forMainFrameOnly: true))
        }

        webView = SwarmWebView(frame: .zero, configuration: config)
        BugReport.watch(webView, name: mode ?? "chat")
        // Links get the system menu on long press (iOS) and right click (Mac); `Bridge` builds it
        // without a page preview.
        webView.allowsLinkPreview = true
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
        // The headers draw their own soft edge (`TopEdgeBlur`); the system's is a hard seam on the
        // Mac and iPad and would stack on ours on iPhone.
        scroll.topEdgeEffect.isHidden = true

#if !targetEnvironment(macCatalyst)
        scrollOffsetObservation = scroll.observe(\.contentOffset) { [weak self] scroll, _ in
            if scroll.isDragging || scroll.isDecelerating { self?.hideCaretWhileScrolling(); return }
            self?.undoKeyboardRevealScroll(scroll)
        }
        webView.suppressFormAccessoryBar()
#endif

        webView.navigationDelegate = bridge
        webView.uiDelegate = bridge
        webView.onReplySelection = { [weak self] in
            self?.sendCommand("replySelection")
        }
        webView.onSelectionAction = { [weak self] id in
            self?.sendCommand("menuPick", payload: ["menu": "selection", "id": id])
        }
        webView.onAttachToWindow = { [weak self] in
            self?.reloadIfNeededOnAttach()
        }
        bridge.host = self
        iconObserver = NotificationCenter.default.addObserver(
            forName: IconIndex.didLoadNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.injectIconNamesIfReady() }
        }
        webView.load(URLRequest(url: self.initialURL))
#if !targetEnvironment(macCatalyst)
        // Track the full native keyboard lifecycle so the web layer never relies on lagging
        // WKWebView visualViewport heuristics (which can freeze --kb-offset > 0 after interactive
        // swipe-down, IME candidate bar changes, or drawer dismissal), and hold scroll writes while
        // the keyboard animates.
        webView.onLayoutChange = { [weak self] in
            self?.handleLayoutChange()
        }
        let center = NotificationCenter.default
        let kbNames: [Notification.Name] = [
            UIResponder.keyboardWillShowNotification,
            UIResponder.keyboardWillHideNotification,
            UIResponder.keyboardDidHideNotification,
            UIResponder.keyboardWillChangeFrameNotification,
            UIResponder.keyboardDidChangeFrameNotification,
        ]
        keyboardObservers = kbNames.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let endFrame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect) ?? .zero
                let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
                let curveRaw = (note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt) ?? 7
                MainActor.assumeIsolated {
                    self?.handleKeyboardNotification(name: name, endFrame: endFrame, duration: duration, curveRaw: curveRaw)
                }
            }
        }
        let hwNames: [Notification.Name] = [
            .GCKeyboardDidConnect,
            .GCKeyboardDidDisconnect,
        ]
        hwKeyboardObservers = hwNames.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncHardwareKeyboard(force: true)
                }
            }
        }
#endif
    }

    deinit {
        patchTask?.cancel()
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        if let iconObserver { NotificationCenter.default.removeObserver(iconObserver) }
#if !targetEnvironment(macCatalyst)
        keyboardSettleTask?.cancel()
        caretShowTask?.cancel()
        for observer in keyboardObservers { NotificationCenter.default.removeObserver(observer) }
        for observer in hwKeyboardObservers { NotificationCenter.default.removeObserver(observer) }
#endif
    }

    /// Tears down message handlers, observers, and closures when a host is explicitly discarded.
    func tearDown() {
        patchTask?.cancel()
        patchTask = nil
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver); self.defaultsObserver = nil }
        if let iconObserver { NotificationCenter.default.removeObserver(iconObserver); self.iconObserver = nil }
#if !targetEnvironment(macCatalyst)
        keyboardSettleTask?.cancel()
        keyboardSettleTask = nil
        caretShowTask?.cancel()
        caretShowTask = nil
        scrollOffsetObservation?.invalidate()
        scrollOffsetObservation = nil
        for observer in keyboardObservers { NotificationCenter.default.removeObserver(observer) }
        keyboardObservers.removeAll()
        for observer in hwKeyboardObservers { NotificationCenter.default.removeObserver(observer) }
        hwKeyboardObservers.removeAll()
#endif
        activeOwnerID = nil
        onAction = nil
        apiProvider = nil
        mentionProvider = nil
        onReloadReady = nil
        onInteraction = nil
        bridge.host = nil
        webView.onAttachToWindow = nil
        webView.onReplySelection = nil
        webView.onSelectionAction = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "swarm")
        webView.stopLoading()
    }

    func claimOwner(_ id: UUID) {
        activeOwnerID = id
    }

    func releaseOwner(_ id: UUID, hide: Bool = true) {
        guard activeOwnerID == id else { return }
        activeOwnerID = nil
        onAction = nil
        apiProvider = nil
        mentionProvider = nil
        onReloadReady = nil
        if hide { setHidden(true) }
    }

    func setHidden(_ hidden: Bool) {
        guard isHidden != hidden else { return }
        isHidden = hidden
        if !hidden { reloadIfNeededOnAttach() }
        guard ready else { return }
        deliver(["type": "setHidden", "hidden": hidden])
    }

    private func reloadIfNeededOnAttach() {
        guard needsReloadOnAttach, webView.window != nil else { return }
        needsReloadOnAttach = false
        webView.load(URLRequest(url: self.initialURL))
    }

    // MARK: Swift -> JS messages

    func setSession(sessionId: String, title: String, state: String, working: Bool,
                    loading: Bool, placeholder: String,
                    question: Question?, error: String?, readOnly: Bool, readOnlyText: String, isWorker: Bool,
                    model: String?, models: [ModelInfo], engine: String = "", folder: String = "", target: Member?,
                    items: [Item], members: [Member], memberStates: [String: AgentState], memberLooks: [String: Look], artifacts: [ArtifactSummary] = [], progress: WorkProgress? = nil,
                    hasOlder: Bool, refreshing: Bool = false, connection: String = "", draft: String,
                    look: [String: Any] = [:]) {
        clearPendingPatch()
        let prevSession = latestBootstrap?["sessionId"] as? String
        let swapping = swap(to: "session:" + sessionId)
        if prevSession != sessionId || readOnly {
            webView.isEditingText = false
        }
        if prevSession != sessionId {
            webView.canReplySelection = false
        }
        let payload: [String: Any] = [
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
            "readOnlyText": readOnlyText,
            "isWorker": isWorker,
            "model": model ?? "",
            "models": models.map { ["id": $0.id, "name": $0.label] },
            "engine": engine,
            "folder": folder,
            "target": target.map { Self.serializeTarget($0, look: memberLooks[$0.name] ?? Looks.member($0)) } ?? NSNull(),
            "items": items.map(Self.serializeItem),
            "members": Self.serializeMembers(members, looks: memberLooks) { memberStates[$0.id] ?? .idle },
            "artifacts": Self.serializeArtifacts(artifacts),
            "progress": progress?.json ?? NSNull(),
            "hasOlder": hasOlder,
            "refreshing": refreshing,
            "connection": connection,
            "draft": draft,
            "look": look,
        ]
        latestBootstrap = payload
        if ready {
            deliver(payload)
            if swapping { armSwap() }
        }
    }

    // MARK: Page transition (DESIGN.md "Page transitions")

    /// What the page shows as a whole: a chat, Home, a board, an artifact. When it changes, the old
    /// content fades out and the new fades in (`PageTransition`).
    private var contentKey: String?
    private var swapMark = 0
    private var swapPending = false
    /// A still picture of the old content, over the web view until the page has taken the new one.
    private var swapCover: UIView?
    /// A chat shown from nothing waits for its transcript (`arrived`), so it fades in whole.
    private var swapAwaitsArrived = false
    /// The composer's height as the page last reported it (`dock`): the swap's picture leaves it out.
    private var dockHeight: CGFloat = 0

    /// Call before the payload for `key` goes to the page. True when it replaces what the page shows.
    ///
    /// The page handles a payload a frame or more after the tap, and a chat then stays hidden until
    /// it sits at its end (`arrive()` in app.js), so the web view cannot show the change itself:
    /// - On screen, a still picture of it (without the composer, which stays live) covers it from the frame of the
    ///   tap. The picture starts to fade once the page has painted the new content (a chat: its transcript still hidden, which
    ///   then fades in by itself).
    /// - Not on screen (a view just mounted, a cold start), it is hidden instead, and fades in whole
    ///   once painted: what it last showed is never seen.
    private func swap(to key: String) -> Bool {
        guard key != contentKey else { return false }
        contentKey = key
        swapMark += 1
        swapPending = true
        if swapCover == nil {
            if ready, webView.alpha == 1, let cover = PageTransition.cover(webView, bottom: dockHeight) {
                swapCover = cover
            } else {
                webView.layer.removeAllAnimations()
                webView.alpha = 0
            }
        }
        swapAwaitsArrived = swapCover == nil && key.hasPrefix("session:")
        if MotionProbe.enabled { MotionProbe.log("swap \(key) cover=\(swapCover != nil) ready=\(ready) window=\(webView.window != nil)") }
        return true
    }

    /// Call once the payload is with the page: ends the swap when the page has painted it (two
    /// frames after it handled it), or after a limit for a page that does not answer.
    private func armSwap() {
        guard swapPending else { return }
        let mark = swapMark
        if MotionProbe.enabled { MotionProbe.log("swap arm \(contentKey ?? "") awaits=\(swapAwaitsArrived)") }
        let done: () -> Void = { [weak self] in
            guard let self, self.swapMark == mark else { return }
            self.endSwap()
        }
        if !swapAwaitsArrived {
            webView.callAsyncJavaScript("await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))",
                                        arguments: [:], in: nil, in: .page) { _ in done() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (swapCover == nil ? 1.2 : 0.3), execute: done)
    }

    private func endSwap() {
        guard swapPending else { return }
        swapPending = false
        swapMark += 1
        if MotionProbe.enabled { MotionProbe.log("swap end \(contentKey ?? "") cover=\(swapCover != nil) alpha=\(webView.alpha)") }
        if let cover = swapCover {
            swapCover = nil
            PageTransition.leave(cover)
        }
        if webView.alpha < 1 { PageTransition.arrive(webView) }
    }

    func setArtifact(sessionId: String, artifact: ArtifactSummary, content: String?, theme: String? = nil) {
        clearPendingPatch()
        if let theme { currentTheme = theme }
        let kind: String = switch artifact.kind {
        case "markdown", "html", "image": artifact.kind
        default: "text"
        }
        var payload: [String: Any] = [
            "type": "setArtifact",
            "sessionId": sessionId,
            "relPath": artifact.relPath,
            "name": artifact.name,
            "kind": kind,
        ]
        if let content { payload["content"] = content }
        if let rawURL = artifact.versionedURL ?? artifact.url {
            payload["url"] = Self.rewriteMediaURL(rawURL)
        }
        if let updatedAt = artifact.updatedAt { payload["updatedAt"] = updatedAt }
        if let theme = theme ?? currentTheme { payload["theme"] = theme }
        let swapping = swap(to: "artifact:\(sessionId):\(artifact.relPath)")
        latestBootstrap = payload
        if ready {
            deliver(payload)
            if swapping { armSwap() }
        }
    }

    /// What the Board pane last sent, so a new post goes over as an append instead of the whole board
    /// (a big swarm's board is megabytes), and member-only updates skip serializing posts altogether.
    private var boardSent: (id: String, count: Int, lastSeq: Int, lastTextLen: Int, view: String)?

    /// The Board pane (`index.html?mode=board`, `Web/board.js`): members, every post, frames.
    /// "board" (the Board pane: every post) or "map" (the Overview's swarm map).
    var boardView = "board"

    func setBoard(swarm: SwarmDetail, looks: [String: Look], coordinator: [String: Any], states: (Member) -> AgentState, theme: String?) {
        if let theme { currentTheme = theme }
        let swapping = swap(to: "board:\(swarm.id):\(boardView)")
        defer { if swapping, ready { armSwap() } }
        let map = boardView == "map"
        let members: [[String: Any]] = swarm.members.map { member in
            var m = Self.serializeMember(member, look: looks[member.name] ?? Looks.member(member), state: states(member))
            m.removeValue(forKey: "lastPost")
            if map {
                m["recent"] = (member.recent ?? []).map { st -> [String: Any] in
                    var d: [String: Any] = ["kind": st.kind, "text": st.text]
                    if let icon = st.icon { d["icon"] = icon }
                    if let ts = st.ts { d["ts"] = ts }
                    if st.running == true { d["running"] = true }
                    return d
                }
            } else {
                m.removeValue(forKey: "activity")
            }
            return m
        }
        let swBase: [String: Any] = [
            "id": swarm.id,
            "title": swarm.title ?? "",
            "members": members,
            "channels": (swarm.channels ?? []).map { c -> [String: Any] in
                ["name": c.name, "archived": c.archived ?? false]
            },
            "frames": (swarm.frames ?? []).map { f -> [String: Any] in
                var d: [String: Any] = ["id": f.id, "url": Self.rewriteMediaURL(f.url)]
                if let seq = f.seq { d["seq"] = seq }
                if let caption = f.caption { d["caption"] = caption }
                if let thumb = f.thumbUrl { d["thumbUrl"] = Self.rewriteMediaURL(thumb) }
                return d
            },
        ]
        var payload: [String: Any] = ["type": "setBoard", "coordinator": coordinator, "view": boardView]
        if let theme = theme ?? currentTheme { payload["theme"] = theme }

        let boardSlice = map ? Array(swarm.board.suffix(40)) : swarm.board
        let lastSeq = boardSlice.last?.seq ?? -1
        let lastTextLen = boardSlice.last?.text.count ?? 0
        let prev = boardSent
        let prevBoard = (latestBootstrap?["swarm"] as? [String: Any])?["board"] as? [[String: Any]]

        if let prev, prev.id == swarm.id, prev.view == boardView,
           prev.count == boardSlice.count, prev.lastSeq == lastSeq, prev.lastTextLen == lastTextLen {
            var fullSw = swBase
            if let prevBoard { fullSw["board"] = prevBoard }
            var fullPayload = payload
            fullPayload["swarm"] = fullSw
            latestBootstrap = fullPayload
            guard ready else { return }
            var msg = payload
            msg["swarm"] = swBase
            msg["postsUnchanged"] = true
            deliver(msg)
            return
        }

        if !map, ready, let prev, prev.id == swarm.id, prev.view == boardView,
           boardSlice.count > prev.count, prev.count > 0,
           boardSlice.indices.contains(prev.count - 1), boardSlice[prev.count - 1].seq == prev.lastSeq {
            let addedPosts = boardSlice[prev.count...].map(Self.serializePost)
            var fullSw = swBase
            if let prevBoard {
                fullSw["board"] = prevBoard + addedPosts
            } else {
                fullSw["board"] = boardSlice.map(Self.serializePost)
            }
            var fullPayload = payload
            fullPayload["swarm"] = fullSw
            latestBootstrap = fullPayload
            boardSent = (swarm.id, boardSlice.count, lastSeq, lastTextLen, boardView)

            var deltaSw = swBase
            deltaSw["board"] = addedPosts
            var msg = payload
            msg["swarm"] = deltaSw
            msg["append"] = true
            deliver(msg)
            return
        }

        let posts = boardSlice.map(Self.serializePost)
        var sw = swBase
        sw["board"] = posts
        payload["swarm"] = sw
        latestBootstrap = payload
        boardSent = (swarm.id, boardSlice.count, lastSeq, lastTextLen, boardView)
        guard ready else { return }
        deliver(payload)
    }

    /// Scrolls the Board pane to a post and opens it.
    func boardJump(seq: Int) { sendOrQueue(["type": "boardJump", "seq": seq]) }

    func boardScrollTop() { sendOrQueue(["type": "boardTop"]) }

    /// Selects a member on the swarm map (nil clears it) without telling the app back.
    func mapSelect(_ name: String?) { sendOrQueue(["type": "mapSelect", "name": name ?? ""]) }

    func boardChannel(_ name: String?) { sendOrQueue(["type": "boardChannel", "channel": name ?? NSNull()]) }

    static func serializePost(_ p: Post) -> [String: Any] {
        var d: [String: Any] = ["seq": p.seq, "agent": p.agent, "text": p.text]
        if let title = p.title, !title.isEmpty { d["title"] = title }
        if let time = p.time { d["time"] = time }
        if let kind = p.kind { d["kind"] = kind }
        if let channel = p.channel { d["channel"] = channel }
        return d
    }

    func setTheme(_ theme: String) {
        guard currentTheme != theme else { return }
        currentTheme = theme
        sendOrQueue(["type": "setTheme", "theme": theme])
    }

    func setHome(mode: String, folders: [Folder], selectedFolder: String?,
                 model: String?, models: [ModelInfo], engines: [HomeEngine] = [], machine: String = "",
                 active: [SessionSummary], sending: Bool, error: String?, draft: String = "") {
        clearPendingPatch()
        webView.canReplySelection = false
        if (latestBootstrap?["type"] as? String) != "setHome" {
            webView.isEditingText = false
        }
        let payload: [String: Any] = [
            "type": "setHome",
            "mode": mode,
            "folders": folders.map(\.path),
            "folderItems": folders.map { ["path": $0.path, "name": $0.name] },
            "selectedFolder": selectedFolder ?? "",
            "model": model ?? "",
            "models": models.map { ["id": $0.id, "name": $0.label] },
            "engines": engines.map { e in
                [
                    "mode": e.mode,
                    "name": e.name,
                    "models": e.models.map { ["id": $0.id, "name": $0.label] },
                    "model": e.model ?? "",
                ] as [String: Any]
            },
            "machine": machine,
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
            "draft": draft,
        ]
        let swapping = swap(to: "home")
        latestBootstrap = payload
        if ready {
            deliver(payload)
            if swapping { armSwap() }
        }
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

    /// Saves picked attachments as draft media and adds them to the composer.
    func stage(_ attachments: [Attachment]) {
        appendAttachments(attachments.map { (ChatMediaCache.shared.saveDraft($0), $0) })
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

    // MARK: Link menu

    /// The menu a link in the page gets on long press or right click: open it as a tap would, open it
    /// in the system browser, copy it, share it.
    func linkMenu(for url: URL) -> UIContextMenuConfiguration {
        let scheme = url.scheme?.lowercased() ?? ""
        var items: [UIMenuElement] = []
        switch scheme {
        case "http", "https":
            items = [
                UIAction(title: "Open", image: UIImage(systemName: "safari")) { [weak self] _ in
                    guard let self else { return }
                    if let onAction { onAction(.openLink(url: url)) } else { UIApplication.shared.open(url) }
                },
                UIAction(title: "Open in Browser", image: UIImage(systemName: "arrow.up.right.square")) { _ in
                    UIApplication.shared.open(url)
                },
                UIAction(title: "Copy Link", image: UIImage(systemName: "link")) { _ in
                    UIPasteboard.general.url = url
                },
                UIAction(title: "Share…", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
                    self?.share(url)
                },
            ]
        case "mailto":
            let address = String(url.absoluteString.dropFirst("mailto:".count)).components(separatedBy: "?")[0]
            items = [
                UIAction(title: "New Mail", image: UIImage(systemName: "envelope")) { _ in UIApplication.shared.open(url) },
                UIAction(title: "Copy Address", image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.string = address.removingPercentEncoding ?? address
                },
            ]
        default:
            // file://, sidecar:// and the like: the page knows how to open them, so open means a tap.
            let copy = scheme == "file"
                ? UIAction(title: "Copy Path", image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.string = url.path(percentEncoded: false)
                }
                : UIAction(title: "Copy Link", image: UIImage(systemName: "link")) { _ in
                    UIPasteboard.general.string = url.absoluteString
                }
            items = [
                UIAction(title: "Open", image: UIImage(systemName: "arrow.up.forward.app")) { [weak self] _ in
                    self?.clickLink(url)
                },
                copy,
            ]
        }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(title: "", children: items)
        }
    }

    private func clickLink(_ url: URL) {
        webView.callAsyncJavaScript(
            """
            for (const a of document.querySelectorAll("a[href]")) {
              if (a.href === href || a.getAttribute("href") === href) { a.click(); break; }
            }
            """,
            arguments: ["href": url.absoluteString],
            in: nil,
            in: .page,
            completionHandler: nil
        )
    }

    private func share(_ url: URL) {
        guard var top = webView.window?.rootViewController else { return }
        while let next = top.presentedViewController { top = next }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = webView
            pop.sourceRect = CGRect(x: webView.bounds.midX, y: webView.bounds.midY, width: 1, height: 1)
        }
        top.present(sheet, animated: true)
    }

    func sendCommand(_ name: String, payload: Any? = nil) {
        if name == "focus" {
            webView.becomeFirstResponder()
        }
        var msg: [String: Any] = ["type": "command", "name": name]
        if let payload { msg["payload"] = payload }
        sendOrQueue(msg)
    }

    /// Room under the toolbar for the native header laid over the page (`ChatHeader`); kept so a
    /// reloaded page gets it again.
    var topInset: Double = 0 {
        didSet { if topInset != oldValue { updateEffectiveTopInset() } }
    }
    /// Minimum total top clearance (`webView.safeAreaInsets.top + inset.top`) for panes that ignore
    /// the split column's navigation-bar safe area on iPadOS.
    var minTopClearance: Double = 0 {
        didSet { if minTopClearance != oldValue { updateEffectiveTopInset() } }
    }
    var bottomInset: Double = 0 {
        didSet { if bottomInset != oldValue { sendInset(top: effectiveTopInset, bottom: bottomInset) } }
    }

    private var lastSentTopInset: Double = 0

    private var effectiveTopInset: Double {
        guard minTopClearance > 0 else { return topInset }
        let safeTop = Double(webView.safeAreaInsets.top)
        return max(topInset, max(0, minTopClearance - safeTop))
    }

    private func updateEffectiveTopInset(force: Bool = false) {
        let next = effectiveTopInset
        guard force || abs(next - lastSentTopInset) > 0.5 else { return }
        lastSentTopInset = next
        sendInset(top: next, bottom: bottomInset)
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
        Perf.count("deliver." + (payload["type"] as? String ?? ""))
        if payload["type"] as? String != "voice" {  // voice states are traced where they start (ensureVoiceController)
            Trace.log("to_web", ["type": payload["type"] as? String ?? "", "page": hostMode ?? "chat",
                                 "session": payload["sessionId"] as? String ?? "",
                                 "upsert": (payload["upsert"] as? [Any])?.count ?? (payload["items"] as? [Any])?.count ?? 0])
        }
        webView.callAsyncJavaScript(
            "window.SwarmChat?.receive(msg)",
            arguments: ["msg": payload],
            in: nil,
            in: .page,
            completionHandler: nil
        )
    }

    private func injectIconNamesIfReady() {
        guard let script = IconIndex.shared.webScript else { return }
        if !hasUserScriptIcons {
            webView.configuration.userContentController.addUserScript(
                WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true)
            )
            hasUserScriptIcons = true
        }
        guard ready, !sentIcons else { return }
        sentIcons = true
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    fileprivate func handleProcessTerminated() {
        ready = false
        sentIcons = hasUserScriptIcons
        boardSent = nil
        needsFullResync = true
        clearPendingPatch()
        queuedMessages.removeAll()
        webView.canReplySelection = false
        webView.isEditingText = false
        Telemetry.log("web_process_terminated")
        if webView.window != nil {
            needsReloadOnAttach = false
            webView.load(URLRequest(url: self.initialURL))
        } else {
            needsReloadOnAttach = true
        }
    }

    fileprivate func handleReady() {
        ready = true
        if MotionProbe.enabled { MotionProbe.log("ready \(hostMode ?? "chat") pending=\(swapPending)") }
        if !sentIcons {
            injectIconNamesIfReady()
        }
        sentDisplay = Self.display
#if targetEnvironment(macCatalyst)
        var initMsg: [String: Any] = [
            "type": "init",
            "platform": "mac",
            "hardwareKeyboard": true,
            "display": sentDisplay, "voice": false,
        ]
#else
        lastHardwareKeyboard = HardwareKeyboard.isConnected
        var initMsg: [String: Any] = [
            "type": "init",
            "platform": "ios",
            "hardwareKeyboard": lastHardwareKeyboard,
            "display": sentDisplay, "voice": false,
            "keyboardOpen": keyboardVisible,
            "keyboardOffset": 0,
            "phone": UIDevice.current.userInterfaceIdiom == .phone,
            "screenRadius": Double(Corner.screen),
        ]
#endif
        if let hostMode { initMsg["mode"] = hostMode }
        if let currentTheme { initMsg["theme"] = currentTheme }
        initMsg["sfSymbols"] = Self.sfSymbolMasks
        if Perf.on { initMsg["perf"] = true }
        deliver(initMsg)
        if isHidden {
            deliver(["type": "setHidden", "hidden": true])
        }
#if DEBUG
        // Simulator screenshots of states that need a tap: `-webEval '<js>'` runs once the page is up.
        if let js = UserDefaults.standard.string(forKey: "webEval"), !js.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.webView.evaluateJavaScript(js, completionHandler: nil)
            }
        }
#endif
        let top = effectiveTopInset
        lastSentTopInset = top
        if top != 0 || bottomInset != 0 {
            var insetMsg: [String: Any] = ["type": "inset"]
            if top != 0 { insetMsg["top"] = top }
            if bottomInset != 0 { insetMsg["bottom"] = bottomInset }
            deliver(insetMsg)
        }
        defaultsObserver = defaultsObserver ?? NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncDisplay() }
        }
        if needsFullResync {
            needsFullResync = false
            if let onReloadReady {
                onReloadReady()
            } else if let latestBootstrap {
                deliver(latestBootstrap)
            }
        } else if let latestBootstrap {
            deliver(latestBootstrap)
        }
        armSwap()
        if !queuedMessages.isEmpty {
            let pending = queuedMessages
            queuedMessages.removeAll()
            for msg in pending {
                if (msg["type"] as? String) == "command", (msg["name"] as? String) == "focus" {
                    webView.becomeFirstResponder()
                }
                deliver(msg)
            }
        }
    }

    private func syncDisplay() {
        let d = Self.display
        guard ready, d != sentDisplay else { return }
        sentDisplay = d
        deliver(["type": "display", "display": d])
    }

#if !targetEnvironment(macCatalyst)
    private func syncHardwareKeyboard(force: Bool = false) {
        let connected = HardwareKeyboard.isConnected
        guard force || connected != lastHardwareKeyboard else { return }
        lastHardwareKeyboard = connected
        guard ready else { return }
        deliver(["type": "hardwareKeyboard", "connected": connected])
    }

    /// Overlap between `view` and a real docked software keyboard, returning 0 for floating/split
    /// iPad keyboards and compact external-keyboard shortcut/IME pills (e.g. iPadOS 27's ~69pt `[双]`
    /// capsule). Inspects `kbInWindow.height` rather than the clipped intersection height so
    /// interactive drag-to-dismiss of a real software keyboard still tracks smoothly down to 0.
    static func dockedSoftwareKeyboardOverlap(endFrame: CGRect, in view: UIView) -> CGFloat {
        guard endFrame.height > 1, let window = view.window else { return 0 }
        let kbInWindow = window.convert(endFrame, from: nil)
        let hit = kbInWindow.intersection(window.bounds)
        guard !hit.isNull, hit.height > 1 else { return 0 }
        // Ignore floating / split iPad keyboards that hover above the bottom edge.
        guard kbInWindow.maxY >= window.bounds.maxY - 20 else { return 0 }
        // Ignore hardware-keyboard compact shortcut bars & narrow floating IME pills.
        let minFullHeight: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 160 : 140
        guard kbInWindow.height >= minFullHeight,
              kbInWindow.width >= window.bounds.width * 0.6 else { return 0 }
        let bottom = (view as? HostContainerView)?.bottomInWindow ?? view.convert(view.bounds, to: window).maxY
        return max(0, bottom - hit.minY)
    }

    private func handleKeyboardNotification(name: Notification.Name, endFrame: CGRect, duration: Double, curveRaw: UInt) {
        let isHide = (name == UIResponder.keyboardWillHideNotification || name == UIResponder.keyboardDidHideNotification)
        let isDid = (name == UIResponder.keyboardDidHideNotification || name == UIResponder.keyboardDidChangeFrameNotification)
        lastKeyboardEndFrame = isHide ? .zero : endFrame
        let anchorView: UIView = webView.owner ?? webView
        let overlap = isHide ? 0 : Self.dockedSoftwareKeyboardOverlap(endFrame: endFrame, in: anchorView)
        let visible = overlap > 1
        if visible && !keyboardVisible {
            scrollAtKeyboard = (webView.scrollView.contentSize.height, webView.scrollView.contentOffset.y)
        }
        keyboardVisible = visible

        if MotionProbe.enabled {
            MotionProbe.log("kb \(name.rawValue.replacingOccurrences(of: "UIKeyboard", with: "")) end=\(NSCoder.string(for: endFrame)) overlap=\(overlap) state=\(UIApplication.shared.applicationState.rawValue)")
        }
        webView.owner?.setKeyboardBottomInset(overlap, duration: isDid ? 0 : duration, curveRaw: curveRaw)

        if visible {
            keyboardSettleTask?.cancel()
            keyboardSettleTask = nil
            guard webView.window != nil else { return }
            let busyMs = isDid ? 0 : Int(duration * 1000) + 150
            deliverKeyboardViewport(busyMs: busyMs, settled: isDid)
            return
        }

        // Keyboard is hiding, hidden, or only an external-keyboard compact pill: unconditionally
        // zero keyboard state and clear any residual WKWebView scrollView insets once settled.
        let busyMs = isDid ? 0 : Int(duration * 1000) + 150
        deliverKeyboardViewport(busyMs: busyMs, settled: isDid)
        if isDid || overlap == 0 {
            resetLeakedScrollInsetsIfHidden()
            scheduleKeyboardHideSettle()
        }
    }

#if !targetEnvironment(macCatalyst)
    /// When the keyboard comes up, WebKit scrolls to reveal the focused composer by its place in the
    /// layout before the keyboard, at the bottom of the taller view: on New Chat the whole page jumped
    /// up by the keyboard's height for a frame, in a short chat the transcript rode up while the composer
    /// waited under the keyboard (probe, 2026-11-30; `focus({preventScroll})` does not stop it). The
    /// composer is fixed and always above the keyboard, so that scroll is undone in the same turn. Only
    /// for a page no taller than the screen and before the page has laid out at the new size: the page
    /// cannot scroll itself then, and afterwards it keeps a chat at its bottom on its own.
    private func undoKeyboardRevealScroll(_ scroll: UIScrollView) {
        guard keyboardVisible, !scroll.isTracking, let at = scrollAtKeyboard else { return }
        guard abs(scroll.contentSize.height - at.height) < 0.5,
              at.height <= (webView.window?.bounds.height ?? 0) + 0.5 else {
            scrollAtKeyboard = nil
            return
        }
        if abs(scroll.contentOffset.y - at.offset) > 0.5 {
            if MotionProbe.enabled { MotionProbe.log("undo keyboard reveal scroll \(scroll.contentOffset.y)") }
            scroll.contentOffset.y = at.offset
        }
    }

    /// The composer is `position: fixed` and the transcript scrolls the document. UIKit draws the
    /// caret at the place WebKit last reported, in document coordinates, and WebKit reports a new one
    /// only when the scroll settles: until then the caret rode up and down with the transcript
    /// (the user, build 274). It is hidden for the length of the scroll.
    private func hideCaretWhileScrolling() {
        guard webView.isEditingText else { return }
        if caretShowTask == nil { setCaret(alpha: 0) }
        caretShowTask?.cancel()
        caretShowTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, let self else { return }
            self.caretShowTask = nil
            self.setCaret(alpha: 1)
        }
    }

    private func setCaret(alpha: CGFloat) {
        func walk(_ v: UIView) {
            // UIKit animates the cursor's own alpha to blink it: fade the layer above it instead.
            if v is UIStandardTextCursorView { v.superview?.layer.sublayers?.first { $0 === v.layer }?.mask = alpha == 0 ? CALayer() : nil }
            else { v.subviews.forEach(walk) }
        }
        walk(webView)
    }
#endif

    private func deliverKeyboardViewport(busyMs: Int, settled: Bool) {
        guard ready else { return }
        var payload: [String: Any] = [
            "type": "viewport",
            "busyMs": busyMs,
            "keyboardOpen": keyboardVisible,
            "keyboardOffset": 0,
        ]
        if settled { payload["settled"] = true }
        deliver(payload)
    }

    private func resetLeakedScrollInsetsIfHidden() {
        guard !keyboardVisible else { return }
        let scroll = webView.scrollView
        if scroll.contentInset != .zero {
            scroll.contentInset = .zero
        }
        if scroll.verticalScrollIndicatorInsets != .zero {
            scroll.verticalScrollIndicatorInsets = .zero
        }
        if !scroll.isTracking && !scroll.isDragging && !scroll.isDecelerating {
            let minY = -scroll.adjustedContentInset.top
            let maxY = max(minY, scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height)
            let clampedY = min(max(scroll.contentOffset.y, minY), maxY)
            if abs(clampedY - scroll.contentOffset.y) > 0.5 {
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: clampedY), animated: false)
            }
        }
        webView.setNeedsLayout()
    }

    private func scheduleKeyboardHideSettle() {
        keyboardSettleTask?.cancel()
        keyboardSettleTask = Task { @MainActor [weak self] in
            // Pass 1: next runloop tick, after WKWebView's own keyboard observer runs.
            await Task.yield()
            guard !Task.isCancelled, let self, !self.keyboardVisible else { return }
            self.resetLeakedScrollInsetsIfHidden()
            self.deliverKeyboardViewport(busyMs: 0, settled: true)

            // Pass 2: after WebContent IPC and SwiftUI layout finish settling.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, !self.keyboardVisible else { return }
            self.resetLeakedScrollInsetsIfHidden()
            self.deliverKeyboardViewport(busyMs: 0, settled: true)
            self.keyboardSettleTask = nil
        }
    }

    private func handleLayoutChange() {
        guard webView.window != nil else { return }
        if minTopClearance > 0 {
            updateEffectiveTopInset()
        }
        if keyboardVisible, !lastKeyboardEndFrame.isEmpty {
            let anchorView: UIView = webView.owner ?? webView
            let overlap = Self.dockedSoftwareKeyboardOverlap(endFrame: lastKeyboardEndFrame, in: anchorView)
            keyboardVisible = overlap > 1
            webView.owner?.setKeyboardBottomInset(overlap, duration: 0, curveRaw: 7)
        } else {
            webView.owner?.setKeyboardBottomInset(0, duration: 0, curveRaw: 7)
        }
        if !keyboardVisible {
            resetLeakedScrollInsetsIfHidden()
            deliverKeyboardViewport(busyMs: 0, settled: true)
        } else {
            deliverKeyboardViewport(busyMs: 0, settled: false)
        }
    }
#endif

    fileprivate func didFinishNavigation() {
#if !targetEnvironment(macCatalyst)
        webView.suppressFormAccessoryBar()
#endif
    }

    fileprivate func handleJSMessage(_ body: [String: Any]) {
        guard let action = body["action"] as? String else { return }
        if action != "telemetry", action != "perf", action != "motionProbe" {
            Trace.log("from_web", ["action": action, "page": hostMode ?? "chat"])
        }
        switch action {
        case "ready":
            handleReady()
        case "arrived":
            Perf.end("switch")
            endSwap()
        case "send":
            onInteraction?()
            let text = (body["text"] as? String) ?? ""
            let mode = (body["mode"] as? String) ?? "steer"
            let rawAtts = (body["attachments"] as? [[String: Any]]) ?? []
            let targetId = (body["targetId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            onAction?(.send(text: text, mode: mode, targetId: targetId, attachments: Self.parseAttachments(rawAtts)))
        case "createSession":
            onInteraction?()
            let mode = (body["mode"] as? String) ?? "chat"
            let folder = (body["folder"] as? String) ?? ""
            let model = body["model"] as? String
            let text = (body["text"] as? String) ?? ""
            let rawAtts = (body["attachments"] as? [[String: Any]]) ?? []
            onAction?(.createSession(mode: mode, folder: folder, model: model, text: text, attachments: Self.parseAttachments(rawAtts)))
        case "stop":
            onInteraction?()
            onAction?(.stop)
        case "retry":
            onInteraction?()
            if let id = body["itemId"] as? String { onAction?(.retry(itemId: id)) }
        case "discard":
            onInteraction?()
            if let id = body["itemId"] as? String { onAction?(.discard(itemId: id)) }
        case "loadOlder":
            onAction?(.loadOlder)
        case "setModel":
            onInteraction?()
            if let m = body["model"] as? String { onAction?(.setModel(model: m)) }
        case "setMode":
            if let m = body["mode"] as? String { onAction?(.setMode(mode: m)) }
        case "setFolder":
            if let f = body["folder"] as? String { onAction?(.setFolder(folder: f)) }
        case "openSession":
            if let sid = body["sessionId"] as? String { onAction?(.openSession(sessionId: sid)) }
        case "answer":
            onInteraction?()
            if let qid = body["questionId"] as? String, let payload = body["payload"] as? String {
                onAction?(.answer(questionId: qid, payload: payload))
            }
        case "openStep":
            onInteraction?()
            if let id = body["itemId"] as? String { onAction?(.openStep(itemId: id)) }
        case "openReasoning":
            onInteraction?()
            if let id = body["fromId"] as? String { onAction?(.openReasoning(fromId: id)) }
        case "openBoardMessage":
            onInteraction?()
            if let m = (body["message"] as? [String: Any]).flatMap(BoardMessage.init) { onAction?(.openBoardMessage(m)) }
        case "openMember":
            if let sid = body["sessionId"] as? String { onAction?(.openMember(sessionId: sid)) }
        case "openArtifact":
            onInteraction?()
            if let relPath = (body["relPath"] as? String) ?? (body["path"] as? String), !relPath.isEmpty {
                let sid = body["sessionId"] as? String
                let url = body["url"] as? String
                onAction?(.openArtifact(sessionId: sid, relPath: relPath, url: url))
            }
        case "openSwarmPane":
            onInteraction?()
            let target = body["target"] as? String
            let seq = body["seq"] as? Int
            let channel = body["channel"] as? String
            onAction?(.openSwarmPane(target: target, seq: seq, channel: channel))
        case "openReel":
            onInteraction?()
            let frameId = body["frameId"] as? String
            let seq = body["seq"] as? Int
            onAction?(.openReel(frameId: frameId, seq: seq))
        case "openFileLink":
            onInteraction?()
            if let path = body["path"] as? String, !path.isEmpty {
                let lineStart = body["lineStart"] as? Int
                let lineEnd = body["lineEnd"] as? Int
                let href = body["href"] as? String
                onAction?(.openFileLink(path: path, lineStart: lineStart, lineEnd: lineEnd, href: href))
            }
        case "pickPhotos":
            onInteraction?()
            onAction?(.pickPhotos)
        case "pickFiles":
            onInteraction?()
            onAction?(.pickFiles)
        case "previewImage":
            let urls = (body["urls"] as? [String]) ?? []
            let idx = (body["index"] as? Int) ?? 0
            if !urls.isEmpty { onAction?(.previewImage(urls: urls, index: idx)) }
        case "draftChanged":
            onInteraction?()
            let sid = (body["sessionId"] as? String) ?? ""
            let text = (body["text"] as? String) ?? ""
            onAction?(.draftChanged(sessionId: sid, text: text))
        case "mentioned":
            if let name = body["name"] as? String { Mentions.picked(name, session: body["session"] as? String) }
        case "copyText":
            onInteraction?()
            if let text = body["text"] as? String { onAction?(.copyText(text: text)) }
        case "haptic":
            // Swipe to quote crossing its threshold (app.js swipeMove).
            UIImpactFeedbackGenerator(style: .light).impactOccurred() // design-lint: allow (swipe to quote, DESIGN.md)
        case "showMarkdown":
            onInteraction?()
            if let text = body["text"] as? String { onAction?(.showMarkdown(text: text)) }
        case "mapSelect":
            let name = body["name"] as? String
            onAction?(.mapSelect(name: name?.isEmpty == false ? name : nil))
        case "retryLoad":
            onInteraction?()
            onAction?(.retryLoad)
        case "motionProbe":
            MotionProbe.log("page \(body["line"] as? String ?? "")")
        case "telemetry":
            if let events = body["events"] as? [[String: Any]] { Telemetry.shared.add(events) }
        case "perf":
            if let stats = body["stats"] as? [String: Any] { Perf.merge(web: stats) }
        case "selectionState":
            let canReply = (body["canReply"] as? Bool) ?? false
            webView.canReplySelection = canReply
            webView.selectionActions = ((body["actions"] as? [[String: Any]]) ?? []).compactMap {
                guard let id = $0["id"] as? String, let title = $0["title"] as? String else { return nil }
                return (id, title, ($0["icon"] as? String) ?? "")
            }
            if canReply { onInteraction?() }
        case "dock":
            dockHeight = CGFloat((body["height"] as? Double) ?? 0)
        case "editingState":
            let editing = (body["editing"] as? Bool) ?? false
            webView.isEditingText = editing
            if editing { onInteraction?() }
        case "menu":
            onInteraction?()
            guard let rect = Self.rect(body), let menu = body["menu"] as? String else { break }
            NativeMenu.present(in: webView, rect: rect, title: body["title"] as? String, rows: NativeMenu.rows(body)) { [weak self] row in
                var payload: [String: Any] = ["menu": menu]
                if let index = row.id as? NSNumber { payload["index"] = index } else { payload["id"] = row.id ?? "" }
                self?.sendCommand("menuPick", payload: payload)
            }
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
        func option(_ o: QuestionOption) -> [String: Any] {
            ["id": o.id ?? "", "name": o.name ?? "Option", "recommended": o.recommended ?? false]
        }
        return [
            "id": q.id,
            "title": q.title,
            "options": q.options.map(option),
            "questions": (q.questions ?? []).map { item -> [String: Any] in
                ["key": item.key, "title": item.title, "multi": item.multi ?? false,
                 "options": item.options.map(option), "other": item.other ?? NSNull()]
            },
        ]
    }

    /// The member a message goes to, with the same look as everywhere else in its swarm.
    static func serializeTarget(_ m: Member, look: Look) -> [String: Any] {
        [
            "id": m.conversation ?? m.id,
            "name": m.name,
            "label": m.label,
            "shape": look.shape,
            "face": look.face,
            "color": look.hex,
        ]
    }

    /// The conversation's own avatar for the live area, with its state and pose in the members' terms
    /// (`Bloub.js` motionOf).
    static func serializeLook(_ look: Look, state: AgentState?) -> [String: Any] {
        let wire = (state ?? .idle).wire
        return ["shape": look.shape, "face": look.face, "color": look.hex, "state": wire.state, "pose": wire.pose]
    }

    /// Members for a page. Their state is never the member row's own: it comes from `states`, which is
    /// `AppModel.agentState`, so a page's marks match the native ones.
    static func serializeMembers(_ members: [Member], looks: [String: Look], states: (Member) -> AgentState) -> [[String: Any]] {
        members.map { serializeMember($0, look: looks[$0.name] ?? Looks.member($0), state: states($0)) }
    }

    static func serializeMember(_ m: Member, look: Look, state: AgentState) -> [String: Any] {
        var out: [String: Any] = [
            "id": m.id,
            "name": m.name,
            "label": m.label,
            "state": state.wire.state,
            "pose": state.wire.pose,
            "shape": look.shape,
            "face": look.face,
            "color": look.hex,
        ]
        if let role = m.role { out["role"] = role }
        if m.isSubagent {
            out["kind"] = "subagent"
            if let parent = m.parent { out["parent"] = parent }
        }
        if look.hollow { out["hollow"] = true }
        if let brief = m.subtitle { out["brief"] = brief }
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

    static func serializeArtifacts(_ artifacts: [ArtifactSummary]) -> [[String: Any]] {
        artifacts.map { a in
            var out: [String: Any] = [
                "id": a.id,
                "name": a.name,
                "relPath": a.relPath,
                "kind": a.kind,
                "userFacing": a.userFacing ?? true,
                "requestFeedback": a.requestFeedback ?? false,
                "approved": a.approved ?? false,
            ]
            if let s = a.summary { out["summary"] = s }
            if let u = a.updatedAt { out["updatedAt"] = u }
            if let m = a.mtime { out["mtime"] = m }
            if let url = a.versionedURL ?? a.url { out["url"] = Self.rewriteMediaURL(url) }
            return out
        }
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
        if item.local == "failed" {
            status = "failed"
        } else if item.queued == true {
            status = "queued"
        } else if let local = item.local {
            status = local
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
        if let ttft = item.ttft { out["ttft"] = ttft }
        if let v = item.pendingSecs { out["pendingSecs"] = v }
        if let v = item.prepSecs { out["prepSecs"] = v }
        if let sender = item.sender { out["sender"] = sender }
        if item.subagent == true { out["subagent"] = true }
        if let v = item.seq { out["seq"] = v }
        if let v = item.channel { out["channel"] = v }
        if let v = item.source { out["source"] = v }
        if item.brief == true { out["brief"] = true }
        if item.kind == "inbox", let v = item.title { out["postTitle"] = v }

        if item.isStep {
            out["title"] = StepText.line(item)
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
            if let v = t.doing { toolDict["doing"] = v }
            if let v = t.done { toolDict["done"] = v }
            if let v = t.act { toolDict["act"] = v }
            if let v = t.detail { toolDict["detail"] = v }
            if let v = t.secs { toolDict["secs"] = v }
            if let v = t.member { toolDict["member"] = v }
            if let v = t.post { toolDict["post"] = v }
            // An answered ask_question renders its questions and answers in the transcript card.
            if t.name == "ask_question" {
                if let v = t.args { toolDict["args"] = v }
                if let v = t.output { toolDict["output"] = v }
            }
            if let posts = t.posts {
                toolDict["posts"] = posts.map { p -> [String: Any] in
                    var d: [String: Any] = ["text": p.text ?? "", "done": p.done ?? false]
                    if let v = p.seq { d["seq"] = v }
                    if let v = p.agent { d["agent"] = v }
                    return d
                }
            }
            if let art = t.artifact {
                var artDict: [String: Any] = [:]
                if let v = art.name { artDict["name"] = v }
                if let v = art.relPath { artDict["relPath"] = v }
                if let v = art.kind { artDict["kind"] = v }
                if let v = art.summary { artDict["summary"] = v }
                if let v = art.userFacing { artDict["userFacing"] = v }
                if let v = art.requestFeedback { artDict["requestFeedback"] = v }
                if let v = art.url { artDict["url"] = Self.rewriteMediaURL(v) }
                toolDict["artifact"] = artDict
            }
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
                // A known picture loads from the app's own cache by its hash, the server only once.
                if let key = m.key, !key.isEmpty, m.isImage, !m.url.hasPrefix("swarm://") {
                    let src = m.thumbUrl ?? m.url
                    var allowed = CharacterSet.urlQueryAllowed
                    allowed.remove(charactersIn: "&+=?#/")
                    md["thumbUrl"] = "swarm://media/\(key)?src=" + (src.addingPercentEncoding(withAllowedCharacters: allowed) ?? src)
                }
                if let w = m.w, let h = m.h, w > 0, h > 0 {
                    md["w"] = w
                    md["h"] = h
                }
                return md
            }
        }
        return out
    }

    /// A rect the page sends ({x, y, w, h} in page points), for anchoring a native menu.
    private static func rect(_ body: [String: Any]) -> CGRect? {
        guard let r = body["rect"] as? [String: Any],
              let x = (r["x"] as? NSNumber)?.doubleValue, let y = (r["y"] as? NSNumber)?.doubleValue,
              let w = (r["w"] as? NSNumber)?.doubleValue, let h = (r["h"] as? NSNumber)?.doubleValue,
              w > 0, h > 0 else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    // MARK: System SF Symbols alpha-mask PNGs for WebView composer controls

    private static let sfSymbolMasks: [String: String] = {
        let specs: [(name: String, weight: UIImage.SymbolWeight, pointSize: CGFloat)] = [
            ("mic", .medium, 18),
            ("stop.fill", .semibold, 14),
            ("xmark", .semibold, 14),
            ("paperplane.fill", .regular, 20),
            ("plus", .medium, 18),
            ("chevron.left", .semibold, 16),
            ("chevron.right", .semibold, 12),
            ("checkmark", .semibold, 15),
            ("sparkle", .medium, 15),
            ("asterisk", .semibold, 15),
            ("laptopcomputer", .regular, 16),
            ("cloud", .regular, 16),
            ("folder", .regular, 16),
            ("house", .regular, 16),
        ]
        var out: [String: String] = [:]
        for spec in specs {
            let config = UIImage.SymbolConfiguration(pointSize: spec.pointSize, weight: spec.weight, scale: .medium)
            guard let raw = UIImage(systemName: spec.name, withConfiguration: config) else { continue }
            let img = raw.withTintColor(.black, renderingMode: .alwaysOriginal)
            let side = ceil(max(img.size.width, img.size.height))
            guard side > 0 else { continue }
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 3.0
            fmt.opaque = false
            let rendered = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: fmt).image { _ in
                img.draw(at: CGPoint(x: (side - img.size.width) * 0.5, y: (side - img.size.height) * 0.5))
            }
            if let png = rendered.pngData() {
                out[spec.name] = "data:image/png;base64," + png.base64EncodedString()
            }
        }
        return out
    }()

    // MARK: Private WebKit Liquid Glass switch (same as the host WebHost)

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
private final class Bridge: NSObject, WKURLSchemeHandler, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    weak var host: ChatWebHost?

    func webView(_ webView: WKWebView, contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
                 completionHandler: @escaping @MainActor (UIContextMenuConfiguration?) -> Void) {
        guard let url = elementInfo.linkURL, let host else {
            completionHandler(nil)
            return
        }
        completionHandler(host.linkMenu(for: url))
    }
    private var loading = Set<ObjectIdentifier>()

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        switch url.host {
        case "app":
            let rawPath = url.path(percentEncoded: true)
            if rawPath.hasPrefix("/__api/") {
                var apiPath = String(rawPath.dropFirst("/__api".count))
                if let query = url.query(percentEncoded: true), !query.isEmpty { apiPath += "?" + query }
                serveAPI(apiPath, url: url, task: task)
                return
            }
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

        case "media":
            let key = String(url.path.dropFirst(url.path.hasPrefix("/") ? 1 : 0))
            if let hit = ChatMediaCache.shared.keyed(key) {
                Self.reply(task, url: url, status: 200, mime: hit.mime, data: hit.data,
                           cacheControl: "private, max-age=86400, immutable")
                return
            }
            let src = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "src" })?.value ?? ""
            guard !key.isEmpty, src.hasPrefix("/v1/"), let api = host?.apiProvider?() else {
                Self.reply(task, url: url, status: 404, mime: "text/plain; charset=utf-8", data: Data("Not found".utf8))
                return
            }
            let token = ObjectIdentifier(task as AnyObject)
            loading.insert(token)
            Task { @MainActor [weak self] in
                let fetched = await ChatMediaCache.shared.fetchRemote(apiPath: src, api: api)
                if let fetched { ChatMediaCache.shared.storeKeyed(fetched.data, mime: fetched.mime, key: key) }
                guard let self, self.loading.remove(token) != nil else { return }
                if let fetched {
                    Self.reply(task, url: url, status: 200, mime: fetched.mime, data: fetched.data,
                               cacheControl: "private, max-age=86400, immutable")
                } else {
                    Self.reply(task, url: url, status: 404, mime: "text/plain; charset=utf-8", data: Data("Not found".utf8))
                }
            }

        case "api":
            var apiPath = url.path(percentEncoded: true)
            if let query = url.query(percentEncoded: true), !query.isEmpty { apiPath += "?" + query }
            serveAPI(apiPath, url: url, task: task)

        default:
            task.didFailWithError(URLError(.unsupportedURL))
        }
    }

    private func serveAPI(_ apiPath: String, url: URL, task: any WKURLSchemeTask) {
        if task.request.httpMethod?.uppercased() == "OPTIONS" {
            Self.reply(task, url: url, status: 204, mime: "text/plain; charset=utf-8", data: Data())
            return
        }
        if apiPath.hasPrefix("/v1/complete/agents") || apiPath.hasPrefix("/v1/agent-labels") {
            serveMentions(url: url, task: task)
            return
        }
        if apiPath.hasPrefix("/v1/complete/") {
            // The composer's / and @ menus: live answers, never cached.
            fetchLive(apiPath, url: url, task: task)
            return
        }
        let cacheControl = (apiPath.contains("/brain/") || apiPath.contains("/frames/"))
            ? "private, max-age=3600"
            : "private, max-age=86400, immutable"
        if let hit = ChatMediaCache.shared.cachedRemote(for: apiPath) {
            Self.reply(task, url: url, status: 200, mime: hit.mime, data: hit.data,
                       cacheControl: cacheControl)
            return
        }
        fetchAPI(apiPath, url: url, cacheControl: cacheControl, task: task)
    }

    private func fetchAPI(_ apiPath: String, url: URL, cacheControl: String, task: any WKURLSchemeTask) {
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
                           cacheControl: cacheControl)
            } else {
                Self.reply(task, url: url, status: 404, mime: "text/plain; charset=utf-8", data: Data("Not found".utf8))
            }
        }
    }

    private func serveMentions(url: URL, task: any WKURLSchemeTask) {
        let key = ObjectIdentifier(task as AnyObject)
        guard let provider = host?.mentionProvider else {
            Self.reply(task, url: url, status: 503, mime: "text/plain; charset=utf-8", data: Data("Unavailable".utf8))
            return
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let session = items.first { $0.name == "session" }?.value.flatMap { $0.isEmpty ? nil : $0 }
        let query = url.path.hasSuffix("/agent-labels") ? nil : (items.first { $0.name == "q" }?.value ?? "")
        loading.insert(key)
        Task { @MainActor [weak self] in
            let data = await provider(session, query)
            guard let self, self.loading.remove(key) != nil else { return }
            Self.reply(task, url: url, status: 200, mime: "application/json; charset=utf-8", data: data, cacheControl: "no-store")
        }
    }

    private func fetchLive(_ apiPath: String, url: URL, task: any WKURLSchemeTask) {
        let key = ObjectIdentifier(task as AnyObject)
        loading.insert(key)
        guard let api = host?.apiProvider?() else {
            _ = loading.remove(key)
            Self.reply(task, url: url, status: 503, mime: "text/plain; charset=utf-8", data: Data("Unavailable".utf8))
            return
        }
        Task { @MainActor [weak self] in
            let data = try? await api.data(apiPath)
            guard let self, self.loading.remove(key) != nil else { return }
            if let data {
                Self.reply(task, url: url, status: 200, mime: "application/json; charset=utf-8", data: data,
                           cacheControl: "no-store")
            } else {
                Self.reply(task, url: url, status: 502, mime: "text/plain; charset=utf-8", data: Data("Failed".utf8))
            }
        }
    }

    private static func reply(_ task: any WKURLSchemeTask, url: URL, status: Int, mime: String, data: Data,
                              cacheControl: String? = nil) {
        var headers: [String: String] = [
            "Content-Type": mime,
            "Content-Length": "\(data.count)",
            "Access-Control-Allow-Origin": "*",
            "Access-Control-Allow-Methods": "GET, OPTIONS",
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

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        host?.handleProcessTerminated()
    }

    /// Only allow our main-frame `swarm://app/index.html` load (including `?mode=artifact`),
    /// allow sandboxed subframe loads (`about:srcdoc` / `about:blank` / `data:` for `<agent-embed>`),
    /// and route external `http(s)://` links into the built-in browser.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else {
            decisionHandler(.cancel)
            return
        }
        if action.targetFrame?.isMainFrame == false {
            if url.scheme == "about" || url.scheme == "data" {
                decisionHandler(.allow)
                return
            }
            if url.scheme == "swarm", (url.host == "api" || url.host == "app"), action.navigationType != .linkActivated {
                decisionHandler(.allow)
                return
            }
            if url.scheme == "http" || url.scheme == "https", action.navigationType == .linkActivated {
                if action.modifierFlags.contains(.command) || host?.onAction == nil {
                    UIApplication.shared.open(url)
                } else {
                    host?.onAction?(.openLink(url: url))
                }
            }
            decisionHandler(.cancel)
            return
        }
        if url.scheme == "swarm" {
            let allowed = action.targetFrame?.isMainFrame == true
                && action.navigationType != .linkActivated
                && url.host == "app"
                && url.path == "/index.html"
            decisionHandler(allowed ? .allow : .cancel)
            return
        }
        if url.scheme == "http" || url.scheme == "https" {
            // A link opens in the app (the pane, or full screen on iPhone); ⌘-click, the browser.
            if action.modifierFlags.contains(.command) || host?.onAction == nil {
                UIApplication.shared.open(url)
            } else {
                host?.onAction?(.openLink(url: url))
            }
        }
        decisionHandler(.cancel)
    }
}

// MARK: - ArtifactWebHost

/// Reusable WebKit host loading `swarm://app/index.html?mode=artifact` for Markdown artifacts
/// (Mermaid, Carousel, Alerts, tables) and standalone HTML Generative UI with live theme sync.
@MainActor
final class ArtifactWebHost {
    let inner: ChatWebHost

    init() {
        inner = ChatWebHost(initialURL: "swarm://app/index.html?mode=artifact", mode: "artifact")
    }

    var webView: SwarmWebView { inner.webView }

    var apiProvider: (() -> API)? {
        get { inner.apiProvider }
        set { inner.apiProvider = newValue }
    }

    var onAction: ((WebAction) -> Void)? {
        get { inner.onAction }
        set { inner.onAction = newValue }
    }

    func setInsets(top: Double, bottom: Double) {
        inner.topInset = top
        inner.bottomInset = bottom
    }

    func setTheme(_ theme: String) {
        inner.setTheme(theme)
    }

    func setArtifact(sessionId: String, artifact: ArtifactSummary, content: String?, theme: String) {
        inner.setArtifact(sessionId: sessionId, artifact: artifact, content: content, theme: theme)
    }
}

struct ArtifactWebView: View {
    let host: ArtifactWebHost

    var body: some View {
        ChatWebView(host: host.inner)
    }
}

// MARK: - BoardWebHost

/// The Board pane's own web view (`index.html?mode=board`): the members tree and every post.
@MainActor
final class BoardWebHost {
    let inner = ChatWebHost(initialURL: "swarm://app/index.html?mode=board", mode: "board")
}

// MARK: - SwiftUI host wrapper

/// Per-mount container view that adopts a shared `WKWebView`. Two containers can be on screen with
/// the same web view at once (Home and a chat cross-fading in the root of the detail stack, both on
/// `nav.rootHost`). Only the last one SwiftUI created or updated owns it (`webView.owner`); the other
/// leaves it alone. Build 48 let both re-adopt it from `layoutSubviews`, and each move re-laid out the
/// other: the main thread spun forever and iOS killed the app whenever a chat was opened from Home.
final class HostContainerView: UIView {
    weak var hostWebView: SwarmWebView?
#if !targetEnvironment(macCatalyst)
    private var lastLayoutSize: CGSize = .zero
    private var lastSafeArea: UIEdgeInsets = .zero
    private var keyboardBottomInset: CGFloat = 0

    func setKeyboardBottomInset(_ inset: CGFloat, duration: Double, curveRaw: UInt) {
        let clamped = max(0, inset)
        guard abs(clamped - keyboardBottomInset) > 0.5 else { return }
        keyboardBottomInset = clamped
        guard let webView = hostWebView, webView.owner === self, webView.superview === self else { return }
        let target = targetWebViewFrame
        Trace.log("web_kb_inset", ["inset": clamped, "from": webView.frame, "to": target, "duration": duration])
        if duration > 0.01 {
            let options = UIView.AnimationOptions(rawValue: (curveRaw << 16) | UIView.AnimationOptions.beginFromCurrentState.rawValue)
            UIView.animate(withDuration: duration, delay: 0, options: options) {
                webView.frame = target
            }
        } else {
            webView.frame = target
        }
    }
#endif

#if !targetEnvironment(macCatalyst)
    /// The foot of the page in window coordinates: the window's bottom when this container stops at
    /// the home indicator's safe area. While a keyboard is up SwiftUI lays the container out that
    /// much shorter, and it stays short when the keyboard goes away with the app in the background
    /// (switched away or locked with the keyboard up): the web view then ended 34 pt above the screen's
    /// foot while the page was still laid out for the whole screen, so the composer's lower corners
    /// were cut off (the user, 2026-12-01). The keyboard inset is measured against the same foot.
    var bottomInWindow: CGFloat? {
        guard let window else { return nil }
        let maxY = convert(bounds, to: window).maxY
        let gap = window.bounds.maxY - maxY
        return gap > 0.5 && gap <= window.safeAreaInsets.bottom + 0.5 ? window.bounds.maxY : maxY
    }
#endif

    private var targetWebViewFrame: CGRect {
#if !targetEnvironment(macCatalyst)
        let foot = bottomInWindow.map { $0 - convert(bounds, to: window).minY } ?? bounds.height
        return CGRect(x: 0, y: 0, width: bounds.width, height: max(0, foot - keyboardBottomInset))
#else
        bounds
#endif
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// SwiftUI made or updated this container: it owns the web view from now on.
    func claim(_ webView: SwarmWebView) {
        hostWebView = webView
        webView.owner = self
        adopt()
    }

    /// Lets go of the web view; a container still showing it takes it back on its next layout.
    func release() {
        if hostWebView?.owner === self { hostWebView?.owner = nil }
        hostWebView = nil
    }

    private func adopt(notifyIfChanged: Bool = false) {
        guard window != nil, let webView = hostWebView else { return }
        if webView.owner == nil { webView.owner = self }
        guard webView.owner === self else { return }
        var adopted = false
        let target = targetWebViewFrame
        if webView.superview !== self || webView.frame != target {
            Trace.log("web_frame", ["from": webView.frame, "to": target, "adopt": webView.superview !== self,
                                    "safe": safeAreaInsets, "animating": UIView.inheritedAnimationDuration > 0])
        }
        if MotionProbe.enabled, webView.superview !== self || webView.frame != target {
            MotionProbe.log("adopt move=\(webView.superview !== self) bounds=\(NSCoder.string(for: bounds)) from=\(NSCoder.string(for: webView.frame)) "
                            + "to=\(NSCoder.string(for: target)) animating=\(UIView.inheritedAnimationDuration > 0)")
        }
        // Layout often runs inside someone else's animation (a navigation push, the keyboard, a
        // SwiftUI transaction). The page must not ride it from its last container's frame: only
        // `setKeyboardBottomInset` animates the web view.
        UIView.performWithoutAnimation {
            if webView.superview !== self {
                // Leaving the window hierarchy resigns first responder, and the composer is often
                // focused just before SwiftUI moves the shared page into the screen that asked for it
                // (New Chat: Home's `onAppear` focuses, then Home's container takes the page). Keep it.
                let hadFocus = webView.containsFirstResponder
                webView.removeFromSuperview()
                webView.translatesAutoresizingMaskIntoConstraints = true
                webView.autoresizingMask = []
                webView.frame = target
                addSubview(webView)
                if hadFocus { webView.becomeFirstResponder() }
                adopted = true
                MotionProbe.shared.watch(webView)
            } else if webView.frame != target {
                webView.frame = target
            }
        }
        webView.onAttachToWindow?()
#if !targetEnvironment(macCatalyst)
        let sizeChanged = bounds.size != lastLayoutSize
        let safeChanged = safeAreaInsets != lastSafeArea
        if adopted || sizeChanged || safeChanged {
            lastLayoutSize = bounds.size
            lastSafeArea = safeAreaInsets
            if notifyIfChanged || adopted {
                webView.onLayoutChange?()
            }
        }
#else
        _ = (adopted, notifyIfChanged)
#endif
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        adopt(notifyIfChanged: true)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        adopt(notifyIfChanged: true)
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        adopt(notifyIfChanged: true)
    }
}

struct ChatWebView: UIViewRepresentable {
    let host: ChatWebHost

    func makeUIView(context: Context) -> HostContainerView {
        let container = HostContainerView()
        container.claim(host.webView)
        return container
    }

    func updateUIView(_ uiView: HostContainerView, context: Context) {
        if uiView.hostWebView !== host.webView || host.webView.owner == nil { uiView.claim(host.webView) }
    }

    static func dismantleUIView(_ uiView: HostContainerView, coordinator: ()) {
        // Never remove `host.webView` if a newer container has already adopted it.
        uiView.release()
    }
}
