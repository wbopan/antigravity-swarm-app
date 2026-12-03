import Foundation
import ObjectiveC
import SwiftUI
import UIKit
import WebKit

/// The app's flight recorder: every telemetry event plus dense probes (keyboard frames, web view
/// frames, requests, stream events, bridge messages, voice states) kept in memory only, the last
/// minute at most. Nothing here is uploaded on its own: a bug report (`BugReport`) takes the last
/// seconds of it, with the same window from both web views (`Web/trace.js`), swarmd and the runner.
enum Trace {
    /// One shared ring; `log` is called from any thread.
    private final class Ring: @unchecked Sendable {
        let lock = NSLock()
        var items: [(t: Double, kind: String, data: [String: Any])?] = Array(repeating: nil, count: Trace.capacity)
        var next = 0
    }
    static let capacity = 4000
    private static let ring = Ring()

    static func log(_ kind: String, _ data: [String: Any] = [:]) {
        let t = Date().timeIntervalSince1970
        ring.lock.lock()
        ring.items[ring.next] = (t, kind, data)
        ring.next = (ring.next + 1) % capacity
        ring.lock.unlock()
    }

    /// The entries of the last `seconds`, oldest first, ready for JSON.
    static func recent(_ seconds: Double, until end: Double = Date().timeIntervalSince1970) -> [[String: Any]] {
        let from = end - seconds
        ring.lock.lock()
        let items = ring.items, start = ring.next
        ring.lock.unlock()
        var out: [[String: Any]] = []
        for i in 0..<capacity {
            guard let e = items[(start + i) % capacity], e.t >= from, e.t <= end + 1 else { continue }
            var row = e.data.mapValues(jsonSafe)
            row["t"] = (e.t * 1000).rounded() / 1000
            row["kind"] = e.kind
            out.append(row)
        }
        return out
    }

    private static func jsonSafe(_ v: Any) -> Any {
        switch v {
        case is String, is Bool, is Int, is NSNull: return v
        case let d as Double: return d.isFinite ? (d * 10).rounded() / 10 : 0
        case let f as CGFloat: return Double(f).isFinite ? (Double(f) * 10).rounded() / 10 : 0
        case let r as CGRect: return [r.minX, r.minY, r.width, r.height].map { ($0 * 10).rounded() / 10 }
        case let s as CGSize: return [s.width, s.height]
        case let i as UIEdgeInsets: return [i.top, i.left, i.bottom, i.right]
        case let a as [Any]: return a.map(jsonSafe)
        case let m as [String: Any]: return m.mapValues(jsonSafe)
        default: return String(describing: v)
        }
    }

    /// Every touch and key press the app gets, at the one place they all pass (`UIWindow.sendEvent`): what was hit
    /// and when. Moves and hovers are left out; the pages record their own detail (`trace.js`).
    @MainActor private static func watchInput() {
        guard let original = class_getInstanceMethod(UIWindow.self, #selector(UIWindow.sendEvent(_:))),
              let traced = class_getInstanceMethod(UIWindow.self, #selector(UIWindow.swarmTracedSendEvent(_:))) else { return }
        method_exchangeImplementations(original, traced)
        // A shake goes from UIApplication straight to the first responder, and WKWebView keeps it for its own
        // undo, so it is caught here, before any responder sees it.
        if let original = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.sendEvent(_:))),
           let traced = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.swarmShakeSendEvent(_:))) {
            method_exchangeImplementations(original, traced)
        }
    }

    @MainActor static func input(_ event: UIEvent, in window: UIWindow) {
        if event.type == .touches, let touches = event.allTouches {
            for touch in touches where touch.phase == .began || touch.phase == .ended || touch.phase == .cancelled {
                let p = touch.location(in: window)
                var data: [String: Any] = ["phase": touch.phase == .began ? "began" : touch.phase == .ended ? "ended" : "cancelled",
                                           "x": Int(p.x), "y": Int(p.y), "type": touch.type == .indirectPointer ? "pointer" : "touch"]
                if touch.phase == .began {
                    data["view"] = touch.view.map { String(describing: type(of: $0)) } ?? ""
                    if touch.tapCount > 1 { data["taps"] = touch.tapCount }
                }
                Trace.log("touch", data)
            }
        } else if event.type == .presses, let presses = (event as? UIPressesEvent)?.allPresses {
            for press in presses where press.phase == .began {
                guard let key = press.key else { continue }
                let named = key.charactersIgnoringModifiers.count != 1 || key.modifierFlags.contains(.command) || key.modifierFlags.contains(.control)
                Trace.log("native_key", ["key": named ? key.charactersIgnoringModifiers : "char", "code": key.keyCode.rawValue,
                                         "mods": Int(key.modifierFlags.rawValue & 0x1F0000)])
            }
        }
    }

    /// System events no single screen owns: the app's life cycle, the keyboard, memory warnings.
    /// One shake sends a begin and an end event; only the first opens a report.
    nonisolated(unsafe) static var shaking = false

    @MainActor static func start() {
        watchInput()
        // A shake files a bug report; iOS would otherwise also offer Undo Typing for the field in focus.
        UIApplication.shared.applicationSupportsShakeToEdit = false
        let center = NotificationCenter.default
        let plain: [(Notification.Name, String)] = [
            (UIApplication.didBecomeActiveNotification, "app_active"),
            (UIApplication.willResignActiveNotification, "app_resign"),
            (UIApplication.didEnterBackgroundNotification, "app_background"),
            (UIApplication.willEnterForegroundNotification, "app_foreground"),
            (UIApplication.didReceiveMemoryWarningNotification, "memory_warning"),
        ]
        for (name, kind) in plain {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                Trace.log(kind, kind == "memory_warning" ? ["footprint_mb": BugReport.footprintMB()] : [:])
            }
        }
        let keyboard: [(Notification.Name, String)] = [
            (UIResponder.keyboardWillShowNotification, "will_show"),
            (UIResponder.keyboardWillHideNotification, "will_hide"),
            (UIResponder.keyboardWillChangeFrameNotification, "will_change"),
            (UIResponder.keyboardDidHideNotification, "did_hide"),
        ]
        for (name, phase) in keyboard {
            center.addObserver(forName: name, object: nil, queue: .main) { note in
                let info = note.userInfo ?? [:]
                let end = (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
                let duration = info[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0
                let local = info[UIResponder.keyboardIsLocalUserInfoKey] as? Bool ?? true
                MainActor.assumeIsolated {
                    let window = BugReport.keyWindow()
                    Trace.log("keyboard", ["phase": phase, "end": end, "duration": duration, "local": local,
                                           "window": window?.bounds.size ?? .zero,
                                           "safe": window?.safeAreaInsets ?? .zero])
                }
            }
        }
    }
}

// MARK: Report

/// What a report carries, taken the moment it is asked for: the window as it was and the last
/// 15 seconds of every log. The sheet only adds a note.
@MainActor @Observable
final class BugDraft: Identifiable {
    let id = UUID()
    let t: Double
    /// Replaced once the pages that came out blank are pasted in (`BugReport.fillBlankPages`).
    var image: UIImage?
    var note = ""
    var sending = false
    var error: String?
    @ObservationIgnored let app: [[String: Any]]
    @ObservationIgnored let context: [String: Any]
    @ObservationIgnored var web: [[String: Any]] = []
    @ObservationIgnored var webReady: Task<Void, Never>?

    init(t: Double, image: UIImage?, app: [[String: Any]], context: [String: Any]) {
        self.t = t
        self.image = image
        self.app = app
        self.context = context
    }
}

@MainActor
enum BugReport {
    static let window: Double = 15

    /// Pages that keep a `SwarmTrace` ring (chat pages, Memory and Plugins), by name.
    private static let webViews = NSMapTable<WKWebView, NSString>.weakToStrongObjects()

    static func watch(_ webView: WKWebView, name: String) {
        webViews.setObject(name as NSString, forKey: webView)
    }

    static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.filter { $0.activationState == .foregroundActive }
        return (active + scenes).lazy.compactMap { s in s.keyWindow ?? s.windows.first { !$0.isHidden } }.first
    }

    /// The class of whatever has the keyboard focus now.
    private static func firstResponder() -> String {
        UIResponder.swarmFound = nil
        UIApplication.shared.sendAction(#selector(UIResponder.swarmReportFirstResponder), to: nil, from: nil, for: nil)
        defer { UIResponder.swarmFound = nil }
        return UIResponder.swarmFound.map { String(describing: type(of: $0)) } ?? ""
    }

    /// What is presented over the window, outermost last (a sheet, an alert, a cover).
    private static func presentedChain() -> [String] {
        var out: [String] = []
        var vc = keyWindow()?.rootViewController?.presentedViewController
        while let v = vc {
            out.append(String(describing: type(of: v)))
            vc = v.presentedViewController
        }
        return out
    }

    nonisolated static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? (Double(info.phys_footprint) / 1_048_576 * 10).rounded() / 10 : 0
    }

    /// Takes the picture and the logs now, then opens the sheet.
    static func begin(model: AppModel, nav: Nav) {
        guard model.bugDraft == nil else { return }
        let started = CACurrentMediaTime()
        let t = Date().timeIntervalSince1970
        let image = screenshot()
        let shotMs = (CACurrentMediaTime() - started) * 1000
        var context: [String: Any] = [
            "chat": nav.current ?? NSNull(), "focused": nav.focusedSessionID ?? NSNull(),
            "page": nav.page.map { "\($0)" } ?? NSNull(), "drawer": "\(nav.drawer)", "pane": "\(nav.pane)",
            "connected": model.connected, "footprint_mb": footprintMB(), "screenshot_ms": (shotMs * 10).rounded() / 10,
            "sessions": model.sessions.count, "working": model.sessions.filter(\.working).map(\.id),
            "first_responder": firstResponder(), "presented": presentedChain(),
            "responder_in": nav.rootHost.webView.containsFirstResponder ? "main"
                : nav.loadedPaneHost?.webView.containsFirstResponder == true ? "pane" : "other",
        ]
        if let w = keyWindow() {
            context["window"] = [w.bounds.width, w.bounds.height]
            context["safe"] = [w.safeAreaInsets.top, w.safeAreaInsets.left, w.safeAreaInsets.bottom, w.safeAreaInsets.right]
            context["scale"] = w.screen.scale
        }
        let draft = BugDraft(t: t, image: image, app: Trace.recent(window + 5, until: t), context: context)
        // The pages' rings are read now too, before the sheet adds its own events.
        let pages = webViews.keyEnumerator().allObjects.compactMap { $0 as? WKWebView }
        draft.webReady = Task { @MainActor in
            var out: [[String: Any]] = []
            for webView in pages {
                let name = webViews.object(forKey: webView).map(String.init) ?? "page"
                let raw = try? await webView.evaluateJavaScript("window.SwarmTrace ? SwarmTrace.dump(\(Int(window + 5))) : null")
                var page: [String: Any] = ["name": name, "visible": webView.window != nil && webView.alpha > 0]
                if let s = raw as? String, let obj = try? JSONSerialization.jsonObject(with: Data(s.utf8)) {
                    page["trace"] = obj
                } else {
                    page["trace"] = NSNull()
                }
                out.append(page)
            }
            draft.web = out
            if let image, let window = keyWindow() {
                draft.image = await fillBlankPages(image, window: window, pages: pages.filter { $0.window === window && !$0.isHidden && $0.alpha > 0 })
            }
        }
        Trace.log("bug_report_open", ["screenshot_ms": shotMs])
        model.bugDraft = draft
    }

    /// The window as it shows. (The window server's picture of it, `MotionProbe.windowImage`, came back as an empty
    /// frame with only the traffic lights on the user's Mac, 2026-12-02.) A wide Mac window is taken at 1x.
    private static func screenshot() -> UIImage? {
        guard let window = keyWindow() else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = window.bounds.width > 1400 ? 1 : min(window.screen.scale, 2)
        return UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            // With pending updates committed first: otherwise a web view can come out black (iPad, 2026-12-02).
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
    }

    /// `drawHierarchy` can leave a web view's content out (black on the iPad, blank on the Mac). Where a page's area of
    /// the picture is one flat color, the page's own snapshot is pasted in.
    private static func fillBlankPages(_ image: UIImage, window: UIWindow, pages: [WKWebView]) async -> UIImage {
        var pastes: [(CGRect, UIImage)] = []
        for page in pages {
            let rect = page.convert(page.bounds, to: window).intersection(window.bounds)
            guard rect.width > 20, rect.height > 20, isFlat(image, rect) else { continue }
            let config = WKSnapshotConfiguration()
            config.afterScreenUpdates = false
            if let shot = try? await page.takeSnapshot(configuration: config) { pastes.append((rect, shot)) }
        }
        Trace.log("bug_report_pasted", ["pages": pastes.count])
        guard !pastes.isEmpty else { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(at: .zero)
            for (rect, shot) in pastes { shot.draw(in: rect) }
        }
    }

    /// Whether `rect` (in points) of the image is a single color: drawn down to 12x12 pixels, every channel within 4.
    private static func isFlat(_ image: UIImage, _ rect: CGRect) -> Bool {
        guard let cg = image.cgImage else { return false }
        let s = image.scale
        let crop = CGRect(x: rect.minX * s, y: rect.minY * s, width: rect.width * s, height: rect.height * s).integral
        guard let part = cg.cropping(to: crop) else { return false }
        let n = 12
        var px = [UInt8](repeating: 0, count: n * n * 4)
        let drawn = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(part, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        guard drawn else { return false }
        for c in 0..<4 {
            var lo = UInt8.max, hi = UInt8.min
            for i in stride(from: c, to: px.count, by: 4) { lo = min(lo, px[i]); hi = max(hi, px[i]) }
            if hi - lo > 4 { return false }
        }
        return true
    }

    static func send(_ draft: BugDraft, model: AppModel) async -> Bool {
        draft.sending = true
        draft.error = nil
        await draft.webReady?.value
        let build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
        var body: [String: Any] = [
            "t": draft.t, "device": Telemetry.device, "build": build, "note": draft.note,
            "system": UIDevice.current.systemVersion, "context": draft.context, "app": draft.app, "web": draft.web,
        ]
        do {
            if let image = draft.image {
                let jpeg = await Task.detached(priority: .userInitiated) { image.jpegData(compressionQuality: 0.7) }.value
                if let jpeg { body["screenshot"] = jpeg.base64EncodedString() }
            }
            let data = try await Task.detached(priority: .userInitiated) { [body = Box(body)] in
                try JSONSerialization.data(withJSONObject: body.value)
            }.value
            _ = try await model.api.postRaw("/v1/reports", body: data, timeout: 60)
            draft.sending = false
            return true
        } catch {
            draft.sending = false
            draft.error = "\(error.localizedDescription)"
            return false
        }
    }

    private struct Box: @unchecked Sendable {
        let value: [String: Any]
        init(_ value: [String: Any]) { self.value = value }
    }
}

extension UIWindow {
    /// Swapped with `sendEvent(_:)` by `Trace.watchInput`: calling it calls the original.
    @objc dynamic func swarmTracedSendEvent(_ event: UIEvent) {
        Trace.input(event, in: self)
        swarmTracedSendEvent(event)
    }
}

extension UIResponder {
    nonisolated(unsafe) static var swarmFound: UIResponder?
    @objc func swarmReportFirstResponder() { UIResponder.swarmFound = self }
}

// MARK: Shake

extension Notification.Name {
    static let deviceShaken = Notification.Name("agentix.deviceShaken")
}

extension UIApplication {
    /// A shake opens a bug report on iPhone and iPad (`RootView`).
    @objc dynamic func swarmShakeSendEvent(_ event: UIEvent) {
        if event.type == .motion, event.subtype == .motionShake, !Trace.shaking {
            Trace.shaking = true
            Trace.log("shake", [:])
            NotificationCenter.default.post(name: .deviceShaken, object: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { Trace.shaking = false }
        }
        swarmShakeSendEvent(event)
    }
}

// MARK: Sheet

struct BugReportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Bindable var draft: BugDraft
    @FocusState private var noteFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                if let image = draft.image {
                    Section {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: 300)
                            .clipShape(.rect(cornerRadius: Corner.tile))
                            .overlay(RoundedRectangle(cornerRadius: Corner.tile).stroke(Color(.separator), lineWidth: 0.5))
                            .accessibilityLabel("Screenshot")
                    }
                }
                Section {
                    TextField("What happened", text: $draft.note, axis: .vertical)
                        .lineLimit(2...8)
                        .focused($noteFocused)
                }
                if let error = draft.error {
                    Section { Text(error).font(.footnote).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Report a Bug")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { close() }
                        .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if draft.sending {
                        ProgressView()
                    } else {
                        Button("Send") { submit() }
                            .keyboardShortcut(.return, modifiers: .command)
                    }
                }
            }
        }
        .presentationDetents([.large])
#if targetEnvironment(macCatalyst)
        .frame(minWidth: 520, minHeight: 560)
        .onAppear { noteFocused = true }
#endif
        .onDisappear {
            model.bugDraft = nil
        }
    }

    private func submit() {
        Task {
            if await BugReport.send(draft, model: model) { close() }
        }
    }

    private func close() {
        model.bugDraft = nil
        dismiss()
    }
}
