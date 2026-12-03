import SwiftUI

@main
struct SwarmApp: App {
    @UIApplicationDelegateAdaptor(SwarmAppDelegate.self) private var appDelegate
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var wentToBackground = false

    init() {
        CrashReport.start()
        Trace.start()
        Perf.start()
        IconFont.register()
#if targetEnvironment(macCatalyst)
        // "Show scroll bars: Automatically" turns every scroller into an always-visible legacy one
        // as soon as macOS sees any pointing device besides the trackpad (a Bluetooth keyboard
        // with a mouse interface is enough). Agentix keeps overlay scrollers that only show while
        // scrolling; an explicit system choice ("Always") still wins over this registered default.
        UserDefaults.standard.register(defaults: ["AppleShowScrollBars": "WhenScrolling"])
        MacWindowTabbing.install()
        MacTitlebarHitRouter.install()
        MacWheelScrollRouter.install()
        MacWindowFrame.install()
#endif
    }

    private var rootView: some View {
        RootView()
            .environment(model)
            .onAppear {
                NotificationManager.shared.attach(model: model)
                // Screenshots and recordings (-open, -cycle): no permission alert over the app.
                if ["cycle", "open", "palette", "bugReport"].allSatisfy({ UserDefaults.standard.string(forKey: $0) == nil }) {
                    NotificationManager.shared.requestAuthorization()
                }
                NotificationManager.shared.updateScenePhase(scenePhase)
                model.consumePendingNotificationDrafts()
                model.start()
            }
    }

    var body: some Scene {
        WindowGroup {
            rootView
        }
        .commands {
            SwarmCommands(model: model)
        }
        .onChange(of: scenePhase) { _, phase in
            Telemetry.log("phase", ["phase": "\(phase)", "connected": model.connected])
            NotificationManager.shared.updateScenePhase(phase)
            if phase != .active { Telemetry.shared.flush() }
            if phase == .active {
                model.consumePendingNotificationDrafts()
                NotificationManager.shared.refreshAuthorizationStatus()
                for id in model.visibleSessionIDs {
                    model.markRead(id)
                }
                model.syncBadge(force: true)
                NotificationManager.shared.reconcileDelivered(sessions: model.sessions)
            }
            // The stream does not survive the background on iPhone, but it only notices after its
            // 60 s idle timeout (telemetry: 36 of 40 iPhone disconnects came right after a return).
            // Pause quietly in the background on iOS so we do not log false disconnects, and reconnect
            // smoothly on return.
#if !targetEnvironment(macCatalyst)
            if phase == .background {
                wentToBackground = true
                model.pauseForBackground()
            }
            if phase == .active, wentToBackground || !model.connected {
                wentToBackground = false
                model.restart()
            }
#else
            if phase == .background { wentToBackground = true }
            if phase == .active, wentToBackground || !model.connected {
                wentToBackground = false
                model.restart()
            }
#endif
        }
#if targetEnvironment(macCatalyst)
        // One Settings window: opening it again brings the open one to the front.
        WindowGroup("Settings", id: "settings", for: String.self) { _ in
            MacSettingsWindow().environment(model)
        }
#endif
    }
}

extension AppModel {
    func openSettings(_ openWindow: OpenWindowAction) {
#if targetEnvironment(macCatalyst)
        MacWindowTabbing.apply()
        openWindow(id: "settings", value: "settings")
#else
        showSettings = true
#endif
    }
}

#if targetEnvironment(macCatalyst)
/// Remembers the chat window's place and size. Catalyst gives a scene that is created again (window
/// closed, then reopened from the Dock) its default frame, and state restoration only covers a
/// relaunch. The frame is saved with AppKit's own string format on every move, resize and close,
/// and put back on the first chat window that appears, unless it no longer lands on any screen.
@MainActor
enum MacWindowFrame {
    private static let key = "macChatWindowFrame"
    private static var observers: [NSObjectProtocol] = []
    /// Windows that may save: restored (or nothing to restore), so their launch size does not
    /// overwrite the saved frame.
    private static var tracked = Set<ObjectIdentifier>()

    static func install() {
        guard observers.isEmpty, UserDefaults.standard.string(forKey: "macWindow") == nil else { return }
        let center = NotificationCenter.default
        for name in ["NSWindowDidBecomeKeyNotification", "NSWindowDidBecomeMainNotification",
                     "NSWindowDidChangeOcclusionStateNotification"] {
            observers.append(center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { note in
                nonisolated(unsafe) let window = note.object as? NSObject
                MainActor.assumeIsolated { restore(window) }
            })
        }
        // A window that opens behind another app never becomes key: catch it when it shows.
        for name in [UIWindow.didBecomeVisibleNotification, UIScene.didActivateNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    allWindows().forEach(restore)
                    // The scene's NSWindow may not exist yet when its UIWindow shows.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        MainActor.assumeIsolated { allWindows().forEach(restore) }
                    }
                }
            })
        }
        for name in ["NSWindowDidMoveNotification", "NSWindowDidResizeNotification", "NSWindowWillCloseNotification"] {
            let closing = name == "NSWindowWillCloseNotification"
            observers.append(center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { note in
                nonisolated(unsafe) let window = note.object as? NSObject
                MainActor.assumeIsolated {
                    save(window)
                    if closing, let window { tracked.remove(ObjectIdentifier(window)) }
                }
            })
        }
    }

    /// A chat window: a scene window that is not Settings (its toolbar is "settings") or a panel.
    private static func isChatWindow(_ window: NSObject?) -> Bool {
        guard let window, NSStringFromClass(type(of: window)).contains("UINSWindow"),
              let mask = window.value(forKey: "styleMask") as? UInt,
              mask & 1 != 0, mask & 8 != 0 // titled, resizable
        else { return false }
        return (window.value(forKeyPath: "toolbar.identifier") as? String) != "settings"
    }

    private static func save(_ window: NSObject?) {
        guard let window, tracked.contains(ObjectIdentifier(window)), isChatWindow(window),
              let mask = window.value(forKey: "styleMask") as? UInt, mask & (1 << 14) == 0, // not full screen
              let frame = window.value(forKey: "stringWithSavedFrame") as? String
        else { return }
        UserDefaults.standard.set(frame, forKey: key)
    }

    private static func restore(_ window: NSObject?) {
        guard let window, !tracked.contains(ObjectIdentifier(window)), isChatWindow(window) else { return }
        // Catalyst sizes a new scene's window after it first becomes key: apply once that settles.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            MainActor.assumeIsolated {
                guard !tracked.contains(ObjectIdentifier(window)) else { return }
                defer { tracked.insert(ObjectIdentifier(window)) }
                guard let saved = UserDefaults.standard.string(forKey: key), onScreen(saved),
                      otherChatWindows(than: window) == 0 else { return }
                window.perform(NSSelectorFromString("setFrameFromString:"), with: saved)
            }
        }
    }

    private static func allWindows() -> [NSObject] {
        let app = MacApp.shared
        return app?.value(forKey: "windows") as? [NSObject] ?? []
    }

    private static func otherChatWindows(than window: NSObject) -> Int {
        allWindows().filter { $0 !== window && isChatWindow($0) && ($0.value(forKey: "isVisible") as? Bool) == true }.count
    }

    /// The saved frame ("x y w h sx sy sw sh") still shows at least a 200 x 100 pt piece on a screen
    /// that is connected now (a display may have been unplugged since).
    private static func onScreen(_ saved: String) -> Bool {
        let n = saved.split(separator: " ").compactMap { Double($0) }
        guard n.count >= 4, n[2] > 0, n[3] > 0,
              let screens = (NSClassFromString("NSScreen") as? NSObject.Type)?.value(forKey: "screens") as? [NSObject]
        else { return false }
        let frame = CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
        return screens.contains { screen in
            guard let visible = (screen.value(forKey: "visibleFrame") as? NSValue)?.cgRectValue else { return false }
            let piece = visible.intersection(frame)
            return piece.width >= 200 && piece.height >= 100
        }
    }
}

/// Keeps macOS from merging Swarm's windows (notably Settings) into native AppKit window tabs.
///
/// `UIKitMacHelper`'s `UINSApplicationDelegate.applicationDidFinishLaunching:` resets
/// `NSWindow.allowsAutomaticWindowTabbing` back to `true` after `SwarmApp.init()` whenever
/// `UIApplicationSupportsMultipleScenes` is enabled. We disable automatic tabbing at startup,
/// immediately after AppKit finishes launching (before the first window is ordered on screen),
/// and on every scene/window lifecycle event, while explicitly setting `tabbingMode = .disallowed`
/// on every existing and newly created `NSWindow` and detaching any restored native tab group.
@MainActor
enum MacWindowTabbing {
    private static let disallowedTabbingMode = 2 // NSWindow.TabbingMode.disallowed
    private static var installed = false
    private static var observers: [NSObjectProtocol] = []

    static func install() {
        // Only touch the NSWindow class before UIApplicationMain runs (do not initialize NSApplication early).
        disableAutomaticTabbing()
        guard !installed else { return }
        installed = true

        let center = NotificationCenter.default
        let appDidFinish = Notification.Name("NSApplicationDidFinishLaunchingNotification")
        let notifications: [Notification.Name] = [
            appDidFinish,
            UIScene.willConnectNotification,
            UIScene.didActivateNotification,
            UIWindow.didBecomeVisibleNotification,
            Notification.Name("NSWindowDidBecomeMainNotification"),
            Notification.Name("NSWindowDidBecomeKeyNotification"),
            Notification.Name("NSWindowDidExposeNotification"),
        ]
        for name in notifications {
            let needsDeferredPass = name == appDidFinish
                || name == UIScene.willConnectNotification
                || name == UIScene.didActivateNotification
                || name == UIWindow.didBecomeVisibleNotification
            let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    apply()
                    if needsDeferredPass {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated { apply() }
                        }
                    }
                }
            }
            observers.append(token)
        }
    }

    static func apply() {
        disableAutomaticTabbing()
        disallowTabbingOnAllWindows()
        applyWindowSizeArgument()
    }

    /// Self-check screenshots: `-macWindow 1440x900` sizes the chat window once at launch, since a
    /// dev build otherwise restores a small saved frame and nothing unattended may resize it.
    /// `-macWindow 1700x940,1100x800` resizes again three seconds later, to check a layout
    /// survives the window shrinking under it.
    private static var sizedWindow = false
    private static func applyWindowSizeArgument() {
        guard !sizedWindow, let arg = UserDefaults.standard.string(forKey: "macWindow") else { return }
        let sizes = arg.split(separator: ",").map { $0.split(separator: "x").compactMap { Double($0) } }
        guard !sizes.isEmpty, sizes.allSatisfy({ $0.count == 2 }),
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }
        sizedWindow = true
        // Too early in launch the request is dropped: ask once the window is up.
        for (i, size) in sizes.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5 + 3 * Double(i)) {
                // Pin both limits for a moment: the window has to shrink as well as grow.
                let limits = scene.sizeRestrictions
                let (minimum, maximum) = (limits?.minimumSize ?? .zero, limits?.maximumSize ?? .zero)
                let target = CGSize(width: size[0], height: size[1])
                limits?.minimumSize = target
                limits?.maximumSize = target
                scene.requestGeometryUpdate(.Mac(systemFrame: CGRect(origin: CGPoint(x: 40, y: 40), size: target))) { error in
                    NSLog("macWindow: \(error)")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    limits?.minimumSize = minimum
                    limits?.maximumSize = maximum
                }
            }
        }
    }

    private static func disableAutomaticTabbing() {
        guard let nsWindowClass: AnyClass = NSClassFromString("NSWindow") else { return }
        let getterSel = NSSelectorFromString("allowsAutomaticWindowTabbing")
        if let getter = class_getClassMethod(nsWindowClass, getterSel) {
            typealias Getter = @convention(c) (AnyClass, Selector) -> ObjCBool
            let allowed = unsafeBitCast(method_getImplementation(getter), to: Getter.self)(nsWindowClass, getterSel)
            if !allowed.boolValue { return }
        }
        let setterSel = NSSelectorFromString("setAllowsAutomaticWindowTabbing:")
        if let setter = class_getClassMethod(nsWindowClass, setterSel) {
            typealias Setter = @convention(c) (AnyClass, Selector, ObjCBool) -> Void
            unsafeBitCast(method_getImplementation(setter), to: Setter.self)(nsWindowClass, setterSel, ObjCBool(false))
        }
    }

    private static func disallowTabbingOnAllWindows() {
        guard let app = MacApp.shared,
              let windows = app.value(forKey: "windows") as? [NSObject] else { return }
        for window in windows where isNSWindow(window) {
            disallowTabbing(on: window)
        }
    }

    private static func disallowTabbing(on window: NSObject) {
        let getModeSel = NSSelectorFromString("tabbingMode")
        let setModeSel = NSSelectorFromString("setTabbingMode:")
        if window.responds(to: setModeSel), let cls: AnyClass = object_getClass(window) {
            var currentMode = -1
            if window.responds(to: getModeSel), let getter = class_getInstanceMethod(cls, getModeSel) {
                typealias Getter = @convention(c) (AnyObject, Selector) -> Int
                currentMode = unsafeBitCast(method_getImplementation(getter), to: Getter.self)(window, getModeSel)
            }
            if currentMode != disallowedTabbingMode, let setter = class_getInstanceMethod(cls, setModeSel) {
                typealias Setter = @convention(c) (AnyObject, Selector, Int) -> Void
                unsafeBitCast(method_getImplementation(setter), to: Setter.self)(window, setModeSel, disallowedTabbingMode)
            }
        }

        // If a window was restored into a native tab group from a prior build, detach extra tabs
        // so the native macOS tab bar disappears immediately.
        let tabbedSel = NSSelectorFromString("tabbedWindows")
        let moveSel = NSSelectorFromString("moveTabToNewWindow:")
        guard window.responds(to: tabbedSel),
              let tabbed = window.value(forKey: "tabbedWindows") as? [NSObject],
              tabbed.count > 1 else { return }
        for extra in tabbed.dropFirst() where extra.responds(to: moveSel) {
            if let cls: AnyClass = object_getClass(extra),
               let method = class_getInstanceMethod(cls, moveSel) {
                typealias Action = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
                unsafeBitCast(method_getImplementation(method), to: Action.self)(extra, moveSel, nil)
            }
        }
    }

    private static func isNSWindow(_ object: NSObject) -> Bool {
        guard let nsWindowClass: AnyClass = NSClassFromString("NSWindow") else { return false }
        return object.isKind(of: nsWindowClass)
    }
}
#endif

/// Where the app is: which conversation is the root of the detail stack, what is pushed on it,
/// and whether the chat list drawer is out. One stable object in the environment, so views that
/// navigate do not depend on closures that differ on every render.
@Observable @MainActor
final class Nav {
    var current: String? {
        didSet {
            if current != oldValue {
                Telemetry.log("nav", session: current, ["what": "current"])
                syncPaneHostVisibility()
            }
        }
    }
    /// Memory or Plugins, from the two rows at the top of the chat list; a chat replaces it.
    var page: Page? {
        didSet {
            if page != oldValue {
                Telemetry.log("nav", ["what": "page", "page": page?.rawValue ?? ""])
                syncPaneHostVisibility()
            }
        }
    }
    let keys = Keys()
    /// Mac: the step shown over the whole window (a sheet there cannot be clicked closed).
    var step: StepRef?
    /// Persistent web view for the root detail area (Home and root chats) so switching threads never reloads.
    @ObservationIgnored let rootHost = ChatWebHost()
    enum Drawer: Equatable {
        case none, threads, swarm
    }

    var drawer: Drawer = .none {
        didSet {
            if drawer != oldValue {
                Telemetry.log("nav", ["what": "drawer", "drawer": "\(drawer)"])
                // Load the worker web view while the Overview shows: its first load takes seconds,
                // and a worker pushed before it is ready slides in blank.
                if drawer == .swarm { _ = paneHost }
                syncPaneHostVisibility()
            }
        }
    }
    var showThreads: Bool {
        get { drawer == .threads }
        set { drawer = newValue ? .threads : (drawer == .threads ? .none : drawer) }
    }
    /// False where the chat list is always visible (iPad, Mac).
    var hasDrawer = false

    /// Tracks active horizontal drawer pans plus a short post-release guard so lifting a finger
    /// off a ThreadRow or MemberRow never fires a spurious Button tap.
    @ObservationIgnored private var drawerDragInFlight = false
    @ObservationIgnored private var drawerDragEndedAt: ContinuousClock.Instant?

    var isIgnoringDrawerTap: Bool {
        if drawerDragInFlight { return true }
        guard let ended = drawerDragEndedAt else { return false }
        return ContinuousClock.now - ended < .milliseconds(200)
    }

    func beginDrawerDrag() {
        drawerDragInFlight = true
        drawerDragEndedAt = nil
    }

    func endDrawerDrag() {
        drawerDragInFlight = false
        drawerDragEndedAt = .now
    }

    /// Per-chat persisted right-pane layout (visibility, selected subpage).
    /// Split width is remembered globally as a ratio (`paneRatio`) so resizing the window,
    /// toggling the sidebar, or switching conversations always preserves the left/right split proportion.
    struct PaneLayout: Codable, Equatable {
        var showPane: Bool
        var pane: Pane
        /// The agent column behind content (see `Nav.agentPane`); optional so older layouts decode.
        var agentPane: Pane?
        /// Legacy field kept optional so existing persisted layouts decode cleanly.
        var paneWidth: Double?
        var artifactSessionID: String?
        var lastUsedAt: Double
    }

    static let defaultPaneRatio: CGFloat = 0.42
    static let minPaneWidth: CGFloat = 300
    static let minMainWidth: CGFloat = 320
    private static let paneRatioKey = "paneRatio"
    private static let paneLayoutsKey = "paneLayouts"
    private static let maxSavedPaneLayouts = 200

    /// Back-reference to the app model so `open(_:)` can synchronously restore per-chat pane layout.
    @ObservationIgnored weak var appModel: AppModel?
    @ObservationIgnored private var paneLayouts: [String: PaneLayout] = [:]
    @ObservationIgnored private(set) var activeLayoutScope: String?
    @ObservationIgnored private var isRestoringLayout = false

    /// iPad and Mac: a swarm's members sit in a pane beside the conversation instead of a sheet.
    var split = false {
        didSet { if split != oldValue { syncPaneHostVisibility() } }
    }
    var showPane = true {
        didSet {
            if showPane != oldValue {
                saveCurrentPaneLayout()
                syncPaneHostVisibility()
            }
        }
    }
    var pane: Pane = .members {
        willSet {
            // The page is still on screen here: keep how it looks for when it comes back.
            if newValue != pane, case .web(let id) = pane { webTabs[id]?.capture() }
        }
        didSet {
            guard pane != oldValue else { return }
            // Content opened from the Overview stands alone; opened from a worker or the Board, it
            // goes beside that agent (`agentPane`), in a third column when the window is wide enough.
            if pane.isAgent {
                agentPane = pane
            } else if oldValue == .members {
                agentPane = nil
            }
            if !split { syncPhoneStack() }
            saveCurrentPaneLayout()
            syncPaneHostVisibility()
        }
    }

    // MARK: iPhone right drawer: a push stack
    //
    // The drawer is a stack of pages over the Overview, like a navigation controller: a page
    // opened from the drawer slides in from the right on top of what was there, and Back or a
    // swipe from the left edge slides it off to reveal the page under it (the user, 2026-11-30).
    // A page opened while the drawer is closed (a link in the main chat) has the chat under it,
    // so popping it slides the whole drawer away. `pane` is always the top of the stack; setting
    // it pushes (or pops back to a page already in the stack).

    /// Pages above the Overview (or above the main chat, see `phoneStackOverChat`), top last.
    var phoneStack: [Pane] = []
    /// The bottom page of `phoneStack` was opened over the main chat, with no Overview under it.
    var phoneStackOverChat = false
    /// How far the top page has slid off to the right, 0...1 (a pop in progress, or a push).
    var phonePop: CGFloat = 0
    @ObservationIgnored private var replacingTop = false

    private func syncPhoneStack() {
        guard !replacingTop else { return }
        if pane == .members {
            phoneStack = []
            phoneStackOverChat = false
            phonePop = 0
            return
        }
        if let i = phoneStack.firstIndex(of: pane) {
            phoneStack.removeSubrange((i + 1)...)
            return
        }
        let pushing = drawer == .swarm
        withoutAnimation {
            if pushing {
                if phoneStack.isEmpty { phoneStackOverChat = false }
                phoneStack.append(pane)
                phonePop = 1
            } else {
                // Opened from the main chat: a fresh stack with the chat under it.
                phoneStack = [pane]
                phoneStackOverChat = true
                phonePop = 0
            }
        }
        if pushing {
            DispatchQueue.main.async { [weak self] in
                withAnimation(Nav.slide) { self?.phonePop = 0 }
            }
        }
    }

    /// Shows `page` in the iPhone drawer: pushed on the drawer's stack when it is open, otherwise
    /// over the main chat with the drawer sliding in.
    func phoneOpen(_ page: Pane) {
        dismissKeyboard()
        if drawer == .swarm {
            pane = page
        } else {
            pane = page
            withAnimation(Nav.slide) { drawer = .swarm }
        }
    }

    /// Swaps the top page without a slide (another artifact picked from the artifact's own menu).
    func phoneReplaceTop(_ page: Pane) {
        guard !phoneStack.isEmpty else { pane = page; return }
        replacingTop = true
        phoneStack[phoneStack.count - 1] = page
        pane = page
        replacingTop = false
    }

    /// Whether popping the top page reveals another page in the drawer (otherwise it reveals the chat).
    var phonePopsInDrawer: Bool {
        !phoneStack.isEmpty && !(phoneStack.count == 1 && phoneStackOverChat)
    }

    /// The drawer's Back: slides the top page off to the page under it, or the drawer off the chat.
    func phoneBack(then done: (() -> Void)? = nil) {
        dismissKeyboard()
        guard phonePopsInDrawer else {
            withAnimation(Self.slide) { drawer = .none } completion: { [weak self] in
                self?.resetPhonePane()
                done?()
            }
            return
        }
        withAnimation(Self.slide) { phonePop = 1 } completion: { [weak self] in
            self?.finishPhonePop()
            done?()
        }
    }

    /// Ends a pop once the top page is off screen: the page under it becomes the top.
    func finishPhonePop() {
        withoutAnimation {
            pane = phoneStack.dropLast().last ?? .members
            phonePop = 0
        }
    }
    /// The agent column (Overview, Board or a worker) that content in `pane` was opened beside.
    /// Equal to `pane` while `pane` is an agent page; nil when content was opened from the Overview.
    var agentPane: Pane? {
        didSet {
            if agentPane != oldValue {
                saveCurrentPaneLayout()
                syncPaneHostVisibility()
            }
        }
    }
    /// Set by `SplitDetail`: the agent column and the content are side by side right now.
    var threeColumns = false {
        didSet { if threeColumns != oldValue { syncPaneHostVisibility() } }
    }

    /// Closes the content column: back to the agent it was opened beside, or the Overview.
    func closeContent() {
        pane = agentPane ?? .members
    }

    // Three columns: main chat, agent, content. Shares of the detail width, with minimum widths.
    static let minMainColumn: CGFloat = 380
    static let minAgentColumn: CGFloat = 340
    static let minContentColumn: CGFloat = 420
    static var threeColumnMinWidth: CGFloat { minMainColumn + minAgentColumn + minContentColumn }
    static let defaultMainShare: CGFloat = 0.36
    static let defaultContentShare: CGFloat = 0.36
    private static let mainShareKey = "columnMainShare"
    private static let contentShareKey = "columnContentShare"
    var mainShare: CGFloat = Nav.savedShare(Nav.mainShareKey, Nav.defaultMainShare) {
        didSet { UserDefaults.standard.set(Double(mainShare), forKey: Self.mainShareKey) }
    }
    var contentShare: CGFloat = Nav.savedShare(Nav.contentShareKey, Nav.defaultContentShare) {
        didSet { UserDefaults.standard.set(Double(contentShare), forKey: Self.contentShareKey) }
    }
    private static func savedShare(_ key: String, _ fallback: CGFloat) -> CGFloat {
        let r = UserDefaults.standard.double(forKey: key)
        return r.isFinite && r > 0.1 && r < 0.8 ? CGFloat(r) : fallback
    }

    /// Main, agent and content widths in `total`, each at least its minimum.
    static func columnWidths(main mainShare: CGFloat, content contentShare: CGFloat,
                             in total: CGFloat) -> (main: CGFloat, agent: CGFloat, content: CGFloat) {
        let content = max(minContentColumn, min(total * contentShare, total - minMainColumn - minAgentColumn))
        let main = max(minMainColumn, min(total * mainShare, total - content - minAgentColumn))
        return (main, max(0, total - main - content), content)
    }
    /// The right pane's share of the detail column (`0.15...0.85`), persisted across window resizes,
    /// sidebar toggles, and conversation switches.
    var paneRatio: CGFloat = {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Nav.paneRatioKey) != nil {
            let r = defaults.double(forKey: Nav.paneRatioKey)
            if r.isFinite, r > 0.05, r < 0.95 {
                return Nav.clampPaneRatio(CGFloat(r))
            }
        }
        return Nav.defaultPaneRatio
    }() {
        didSet {
            let clamped = Self.clampPaneRatio(paneRatio)
            if abs(clamped - paneRatio) > 0.0001 {
                paneRatio = clamped
                return
            }
            UserDefaults.standard.set(Double(paneRatio), forKey: Self.paneRatioKey)
        }
    }

    static func clampPaneRatio(_ ratio: CGFloat) -> CGFloat {
        min(0.85, max(0.15, ratio))
    }

    /// Keeps the pane at least `minPaneWidth` (300 pt) and the conversation at least `minMainWidth` (320 pt).
    static func clampPane(_ w: CGFloat, in total: CGFloat) -> CGFloat {
        max(minPaneWidth, min(w, max(minPaneWidth, total - minMainWidth)))
    }

    static func paneWidth(forRatio ratio: CGFloat, in total: CGFloat) -> CGFloat {
        clampPane(total * clampPaneRatio(ratio), in: total)
    }

    static func paneRatio(forWidth width: CGFloat, in total: CGFloat) -> CGFloat {
        guard total > 0 else { return defaultPaneRatio }
        return clampPaneRatio(width / total)
    }
    /// The member conversation open in the pane, created lazily so iPhone never spins up an unused WebContent process.
    @ObservationIgnored private var _paneHost: ChatWebHost?
    var paneHost: ChatWebHost {
        if let existing = _paneHost { return existing }
        let created = ChatWebHost()
        _paneHost = created
        return created
    }
    var loadedPaneHost: ChatWebHost? { _paneHost }

    /// Pooled lazy web hosts for the Board pane and Artifact viewer so switching
    /// views never creates or leaks extra `WKWebView` / WebContent processes.
    @ObservationIgnored private var _boardHost: BoardWebHost?
    var boardHost: BoardWebHost {
        if let existing = _boardHost { return existing }
        let created = BoardWebHost()
        _boardHost = created
        return created
    }
    var loadedBoardHost: BoardWebHost? { _boardHost }

    @ObservationIgnored private var _artifactHost: ArtifactWebHost?
    var artifactHost: ArtifactWebHost {
        if let existing = _artifactHost { return existing }
        let created = ArtifactWebHost()
        _artifactHost = created
        return created
    }
    var loadedArtifactHost: ArtifactWebHost? { _artifactHost }

    @ObservationIgnored private var sceneActive = true

    func setSceneActive(_ active: Bool) {
        guard sceneActive != active else { return }
        sceneActive = active
        syncPaneHostVisibility()
    }

    /// Tells every loaded `ChatWebHost` whether it is currently visible so hidden WebViews pause animations/RAF.
    func syncPaneHostVisibility() {
        guard sceneActive else {
            rootHost.setHidden(true)
            _paneHost?.setHidden(true)
            _boardHost?.inner.setHidden(true)
            _artifactHost?.inner.setHidden(true)
            return
        }
        rootHost.setHidden(page != nil)

        let paneVisible: Bool
        var visiblePanes: [Pane] = []
        if split {
            paneVisible = showPane && current != nil && page == nil
            if paneVisible {
                visiblePanes.append(pane)
                if threeColumns, let agentPane { visiblePanes.append(agentPane) }
            }
        } else {
            paneVisible = drawer == .swarm && current != nil && page == nil
            if paneVisible {
                visiblePanes.append(pane)
            }
        }

        let showsMember = visiblePanes.contains { if case .member = $0 { return true }; return false }
        let showsBoard = visiblePanes.contains { $0 == .board }
        let showsArtifact = visiblePanes.contains { if case .artifact = $0 { return true }; return false }

        _paneHost?.setHidden(!showsMember)
        _boardHost?.inner.setHidden(!showsBoard)
        _artifactHost?.inner.setHidden(!showsArtifact)
    }

    /// What the pane shows: Overview (`members`), Board, an agent's chat, a web page, desktop, artifact, reel or graph.
    enum Pane: Hashable, Codable {
        case members, board
        case member(String)
        case web(UUID)
        /// An artifact file (relative path inside `brain/<conv>/`).
        case artifact(String)
        /// Swarm progress screenshot reel.
        case reel
        /// A text file on the work Mac, from a `file://` link.
        case file(FileRef)

        var isArtifact: Bool {
            if case .artifact = self { return true }
            return false
        }

        /// Overview, Board and worker chats live in the agent column; everything else is content.
        var isAgent: Bool {
            switch self {
            case .members, .board, .member: return true
            default: return false
            }
        }
    }

    /// Each swarm's closable tabs (agents and pages) by its coordinator's id; see `PaneTabs.swift`.
    var tabs: [String: [Pane]]
    @ObservationIgnored var webTabs: [UUID: WebTab]
    /// Session that owns the currently open `.artifact(relPath)` in the right pane.
    var artifactSessionID: String? {
        didSet { if artifactSessionID != oldValue { saveCurrentPaneLayout() } }
    }
    /// Requested frame id when jumping directly to Progress Reel from Board or chat.
    var selectedReelFrameID: String?
    /// Requested Board post `#seq` to scroll to and highlight.
    var highlightBoardSeq: Int?
    /// Requested Board channel filter when jumping from a link.
    var selectedBoardChannel: String?
    /// Web tabs whose page is loaded, oldest first.
    @ObservationIgnored var livePages: [UUID] = []

    init() {
        (tabs, webTabs) = Self.loadTabs()
        paneLayouts = Self.loadPaneLayouts()
    }

    private static func loadPaneLayouts() -> [String: PaneLayout] {
        guard let data = UserDefaults.standard.data(forKey: paneLayoutsKey),
              let saved = try? JSONDecoder().decode([String: PaneLayout].self, from: data) else { return [:] }
        return saved
    }

    private func persistPaneLayouts() {
        if paneLayouts.count > Self.maxSavedPaneLayouts {
            let keep = paneLayouts
                .sorted { $0.value.lastUsedAt > $1.value.lastUsedAt }
                .prefix(Self.maxSavedPaneLayouts)
            paneLayouts = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(paneLayouts) {
            UserDefaults.standard.set(data, forKey: Self.paneLayoutsKey)
        }
    }

    private func saveCurrentPaneLayout() {
        guard split, !isRestoringLayout, let scope = activeLayoutScope else { return }
        paneLayouts[scope] = PaneLayout(
            showPane: showPane,
            pane: pane,
            agentPane: agentPane,
            paneWidth: nil,
            artifactSessionID: pane.isArtifact ? artifactSessionID : nil,
            lastUsedAt: Date().timeIntervalSince1970
        )
        persistPaneLayouts()
    }

    /// Saves the outgoing chat's right-pane layout and restores (or initializes) the layout for `scopeID`.
    func activatePaneLayout(for scopeID: String?, model: AppModel? = nil) {
        let resolvedModel = model ?? appModel
        if let resolvedModel { appModel = resolvedModel }
        guard activeLayoutScope != scopeID else { return }

        if activeLayoutScope != nil {
            saveCurrentPaneLayout()
        }
        // The outgoing chat's page is still on screen: keep how it looks for when it comes back.
        for shown in [pane, agentPane] {
            if case .web(let id)? = shown { webTabs[id]?.capture() }
        }
        activeLayoutScope = scopeID
        isRestoringLayout = true
        defer { isRestoringLayout = false }

        guard let scopeID, split else {
            resetPhonePane()
            return
        }

        let swarm = resolvedModel?.swarm(for: scopeID)
        let isSwarm = (swarm != nil) || ((resolvedModel?.summary(scopeID)?.members ?? 0) > 0)

        if var saved = paneLayouts[scopeID] {
            let validated = validatedPane(
                saved.pane,
                artifactSessionID: saved.artifactSessionID,
                for: scopeID,
                isSwarm: isSwarm,
                swarm: swarm
            )
            showPane = saved.showPane
            pane = validated.pane
            agentPane = validated.pane.isAgent ? validated.pane
                : saved.agentPane.map { validatedAgent($0, isSwarm: isSwarm, swarm: swarm) }
            artifactSessionID = validated.artifactSessionID
            saved.pane = validated.pane
            saved.agentPane = agentPane
            saved.artifactSessionID = validated.artifactSessionID
            saved.lastUsedAt = Date().timeIntervalSince1970
            paneLayouts[scopeID] = saved
            persistPaneLayouts()
        } else {
            // Unvisited chat: swarms default open on wide screens, single chats default collapsed.
            showPane = isSwarm
            pane = .members
            agentPane = .members
            artifactSessionID = nil
        }
    }

    /// Re-validates the active pane once async swarm/machine metadata finishes loading, and applies
    /// the default open state if a brand-new unvisited chat turns out to be a swarm.
    func validateRestoredPane(for scopeID: String, swarm: SwarmDetail?) {
        guard split, !isRestoringLayout, activeLayoutScope == scopeID else { return }
        let isSwarm = (swarm != nil) || ((appModel?.summary(scopeID)?.members ?? 0) > 0)
        if paneLayouts[scopeID] == nil, isSwarm, !showPane {
            isRestoringLayout = true
            showPane = true
            isRestoringLayout = false
        }
        let validated = validatedPane(
            pane,
            artifactSessionID: artifactSessionID,
            for: scopeID,
            isSwarm: isSwarm,
            swarm: swarm
        )
        if validated.pane != pane || validated.artifactSessionID != artifactSessionID {
            pane = validated.pane
            artifactSessionID = validated.artifactSessionID
        }
        if let agent = agentPane, !pane.isAgent {
            let checked = validatedAgent(agent, isSwarm: isSwarm, swarm: swarm)
            if checked != agent { agentPane = checked }
        }
    }

    private func validatedAgent(_ candidate: Pane, isSwarm: Bool, swarm: SwarmDetail?) -> Pane {
        guard candidate.isAgent, let scope = activeLayoutScope else { return .members }
        return validatedPane(candidate, artifactSessionID: nil, for: scope, isSwarm: isSwarm, swarm: swarm).pane
    }

    private func validatedPane(_ candidate: Pane, artifactSessionID savedArtSID: String?,
                               for scopeID: String, isSwarm: Bool, swarm: SwarmDetail?) -> (pane: Pane, artifactSessionID: String?) {
        switch candidate {
        case .members:
            return (.members, nil)
        case .board, .reel:
            return isSwarm ? (candidate, nil) : (.members, nil)
        case .member(let convID):
            guard isSwarm else { return (.members, nil) }
            if let swarm {
                let exists = convID == swarm.id || swarm.members.contains(where: { $0.conversation == convID })
                guard exists else { return (.members, nil) }
            }
            return (.member(convID), nil)
        case .web(let tabID):
            guard webTabs[tabID] != nil, tabs(in: scopeID).contains(.web(tabID)) else {
                return (.members, nil)
            }
            return (.web(tabID), nil)
        case .artifact(let relPath):
            let ownerSID = savedArtSID ?? scopeID
            let belongsToScope = ownerSID == scopeID || ownerSID == swarm?.id
                || (swarm?.members.contains(where: { $0.conversation == ownerSID }) == true)
            guard belongsToScope else { return (.members, nil) }
            if let known = appModel?.artifacts(for: ownerSID), !known.isEmpty,
               !known.contains(where: { $0.relPath == relPath }) {
                return (.members, nil)
            }
            return (.artifact(relPath), ownerSID)
        case .file(let ref):
            return (.file(ref), nil)
        }
    }

    /// The worker chat on screen in the pane: the pane itself, or the agent column beside content.
    var paneMember: String? {
        if case .member(let id) = pane { return id }
        if threeColumns, case .member(let id)? = agentPane { return id }
        return nil
    }

    /// Opens a member beside the conversation; the conversation itself goes back to Overview.
    func showMember(_ conversation: String) {
        showAgent(conversation == current ? .members : .member(conversation))
    }

    /// Shows an agent page; with three columns on screen it replaces the agent column and the
    /// content stays open beside it.
    func showAgent(_ agent: Pane) {
        if threeColumns, showPane, !pane.isAgent {
            agentPane = agent
        } else {
            pane = agent
        }
        showPane = true
    }

    func openArtifact(_ relPath: String, in sessionID: String) {
        guard !relPath.isEmpty else { return }
        artifactSessionID = sessionID
        if split {
            pane = .artifact(relPath)
            showPane = true
        } else {
            phoneOpen(.artifact(relPath))
        }
    }

    /// Opens a file from a `file://` link beside the conversation (iPad, Mac) or over it (iPhone);
    /// an HTML file opens as a web page in `scope`.
    func openFile(_ ref: FileRef, in scope: String?) {
        guard !ref.path.isEmpty else { return }
        if ref.isPage {
            openWeb(URL(fileURLWithPath: ref.path), in: scope)
            return
        }
        if split {
            pane = .file(ref)
            showPane = true
        } else {
            phoneOpen(.file(ref))
        }
    }

    func openReel(frameID: String? = nil) {
        selectedReelFrameID = frameID
        if split {
            pane = .reel
            showPane = true
        } else {
            phoneOpen(.reel)
        }
    }

    func openBoard(seq: Int? = nil, channel: String? = nil) {
        highlightBoardSeq = seq
        if let channel, !channel.isEmpty { selectedBoardChannel = channel }
        if split {
            showAgent(.board)
        } else {
            phoneOpen(.board)
        }
    }

    func togglePane() {
        if split {
            if showPane { dismissKeyboard() }
            withAnimation(Motion.slow) { showPane.toggle() }
        } else {
            let opening = drawer != .swarm
            dismissKeyboard()
            withAnimation(Nav.slide) { drawer = opening ? .swarm : .none }
        }
    }

    /// Puts a worker in the main column the way a chat from the list goes there: an instant swap in
    /// the main web view, with its swarm's Overview kept on the right. (A pushed route used to play
    /// a full-screen slide, popped back to the coordinator when the pane opened another worker, and
    /// left the second of two pushed workers unable to scroll in the shared worker web view.)
    func openInMain(_ id: String) {
        open(id)
        // iPhone: the drawer resets itself once it has slid away (`resetPhonePane`).
        if split, pane == .member(id) { pane = .members }
    }

    /// The drawers' slide (open, close, follow a finger's release).
    static let slide = Motion.slow

    /// Opens a chat in the main column, from anywhere: the chat list (agent or pinned worker row),
    /// the right drawer, a link, a shortcut. The chat changes at once and without animation (an
    /// animated change cross-faded Home into the chat and the old header into the new one); an open
    /// iPhone drawer slides closed over it. Callers do not wrap this in `withAnimation`: before
    /// build 182 only the agent rows did, so a pinned worker row (and the right drawer) dropped the
    /// drawer in one frame instead of sliding it back.
    func open(_ id: String) {
        if id != current { Perf.begin("switch"); RecentUse.note(id) }
        withoutAnimation {
            page = nil
            if id != current {
                activatePaneLayout(for: id)
            }
            current = id
        }
        slideClosed()
    }

    func openPage(_ p: Page) {
        withoutAnimation {
            if current != nil { activatePaneLayout(for: nil) }
            current = nil
            page = p
        }
        slideClosed()
    }

    func home() {
        withoutAnimation {
            page = nil
            activatePaneLayout(for: nil)
            current = nil
        }
        slideClosed()
    }

    /// iPhone: slides an open drawer closed (and drops the keyboard of a chat inside it).
    func slideClosed() {
        guard drawer != .none else { return }
        dismissKeyboard()
        withAnimation(Self.slide) { drawer = .none }
    }

    private func withoutAnimation(_ body: () -> Void) {
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet, body)
    }

    /// iPhone: puts the right drawer back on the Overview when the chat changes. When the change
    /// came from inside that drawer (a worker opened in the main column, the coordinator row), the
    /// drawer is sliding away with the tapped page on it: the reset waits until it is off screen,
    /// unless something else opened a page in it meanwhile.
    func resetPhonePane(afterSlide: Bool = false) {
        let reset = { [weak self] in
            guard let self else { return }
            self.pane = .members
            self.agentPane = .members
            self.artifactSessionID = nil
        }
        guard afterSlide || drawer == .swarm, pane != .members else { return reset() }
        let tapped = pane
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in
            guard let self, self.pane == tapped else { return }
            self.withoutAnimation(reset)
        }
    }

    func toggle() {
        let opening = drawer != .threads
        if opening { dismissKeyboard() }
        withAnimation(Nav.slide) { drawer = opening ? .threads : .none }
    }

    func close() { slideClosed() }
}

#if !targetEnvironment(macCatalyst)
/// Lays its content out at the size it had when the window was last active.
///
/// iPadOS resizes a scene in the background to take app-switcher snapshots (other orientation,
/// narrower). With the right pane open the split view gets only the width the pane leaves, which in
/// those sizes is too narrow for its sidebar, so it folded the sidebar and came back folded, and
/// putting it back afterwards flashed (the user, 2026-11-26). Without the pane it stayed wide enough,
/// which is why only an open pane showed it. The live size comes back a moment after the window is
/// active again, by when the system has restored the real size.
struct FrozenWhileAway<Content: View>: View {
    let live: Bool
    @ViewBuilder var content: Content
    @State private var frozen: CGSize?

    var body: some View {
        GeometryReader { geo in
            let size = frozen ?? geo.size
            content
                .frame(width: size.width, height: size.height)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .onChange(of: live, initial: true) { _, isLive in
                    if !isLive {
                        if frozen == nil { frozen = geo.size }
                    } else if frozen != nil {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            if live { frozen = nil }
                        }
                    }
                }
        }
    }
}
#endif

/// The pages above the chats in the chat list.
enum Page: String, Hashable, CaseIterable {
    case instructions, plugins

    var title: String { self == .instructions ? "Instructions" : "Plugins" }
    var symbol: String { self == .instructions ? "doc.text" : "puzzlepiece.extension" }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openWindow) private var openWindow
    @AppStorage(Prefs.appearance) private var appearance = "system"
    @State private var nav = Nav()
    @State private var dragOffset: CGFloat = 0
    @State private var isDraggingDrawer = false
    /// The current right swipe pops the drawer's top page rather than moving the drawer.
    @State private var poppingPage = false
    /// The layout in use (drawer when true); changes only while the window is active (`applySize`).
    @State private var compact: Bool?
    /// When the window last became active: the snapshot resizes can still land just after that.
    @State private var activeSince = Date.distantPast
    /// What the split view last said it shows, even when that write was dropped.
    @State private var splitShows: NavigationSplitViewVisibility?

    private var activeSwarm: SwarmDetail? {
        nav.active.flatMap { model.swarm(for: $0) }
    }

    /// The window is in front. The Mac takes no background snapshots, and an inactive Mac window can
    /// still be resized, so it always counts.
    private var live: Bool {
#if targetEnvironment(macCatalyst)
        true
#else
        scenePhase == .active
#endif
    }

    /// Lays the window out for a size class: drawer on compact, split view otherwise.
    private func applySize(_ size: UserInterfaceSizeClass?) {
        compact = size == .compact
        nav.appModel = model
        nav.hasDrawer = size == .compact
        nav.split = size != .compact
        if size == .compact {
            nav.drawer = .none
            nav.phoneStack = nav.pane == .members ? [] : [nav.pane]
            nav.phoneStackOverChat = nav.pane != .members
            nav.phonePop = 0
            dragOffset = 0
            isDraggingDrawer = false
        } else {
            nav.activatePaneLayout(for: nav.active, model: model)
            if nav.pane != .members { nav.showPane = true }
        }
    }

    /// The split view writes the sidebar's visibility back when it shows or hides it; writes from a
    /// window in the background come from the snapshot resizes, not from the user, and are dropped.
    private var sidebarColumns: Binding<NavigationSplitViewVisibility> {
        Binding(get: { nav.keys.columns }, set: { value in
            let shown: NavigationSplitViewVisibility = value == .detailOnly ? .detailOnly : .all
            splitShows = shown
            let settled = Date().timeIntervalSince(activeSince) > 1
            Telemetry.log("sidebar", ["shown": shown == .all, "want": nav.keys.columns == .all,
                                      "phase": "\(scenePhase)", "settled": settled, "kept": live && settled])
            guard live, settled else { return }
            nav.keys.columns = shown
        })
    }

    /// The split view hides its sidebar on its own while iPadOS resizes the scene for a snapshot.
    /// Dropping that write keeps the wanted state, but SwiftUI only pushes a changed value to the
    /// split view, so it stayed folded (the user, 2026-11-26). Once the window has settled, a split view
    /// that disagrees is given its state again, without animation.
    private func reassertSidebar() {
        guard live, compact == false else { return }
        let want = nav.keys.columns
        let hidden = splitShows == .detailOnly || !nav.keys.sidebarVisible
        let disagrees = want == .all ? hidden : splitShows == .all
        guard disagrees else { return }
        Telemetry.log("sidebar", ["reassert": want == .all, "splitShows": splitShows.map { $0 == .all } as Any,
                                  "mounted": nav.keys.sidebarVisible])
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) { nav.keys.columns = want == .all ? .detailOnly : .all }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            withTransaction(quiet) { nav.keys.columns = want }
            splitShows = want
        }
    }

    var body: some View {
        let _ = Perf.count("body.RootView")
        @Bindable var model = model
        Group {
            if compact ?? (sizeClass == .compact) {
                // iPhone: left Chats stays a push-aside drawer; right Overview replaces 100% of the screen
                // with a clean edge-to-edge horizontal page slide (no partial floating gap or scrim).
                GeometryReader { geo in
                    let fullWidth = geo.size.width + geo.safeAreaInsets.leading + geo.safeAreaInsets.trailing
                    let leftWidth = min(fullWidth * 0.84, 360)
                    let rightWidth = fullWidth
                    let swarm = activeSwarm
                    let scopeID = nav.active
                    let canOpenLeft = true
                    let canOpenRight = scopeID != nil
                    // Pages that scroll or draw sideways (web views, the reel) pop only from the
                    // left edge or the top bar, so the swipe never steals the page's own drags.
                    let rightCloseMaxX: CGFloat? = {
                        guard nav.drawer == .swarm else { return nil }
                        switch nav.pane {
                        case .member, .web, .artifact, .reel: return Space.edgeSwipe
                        default: return nil
                        }
                    }()
                    let shift: CGFloat = switch nav.drawer {
                    case .none:
                        max(canOpenRight ? -rightWidth : 0, min(canOpenLeft ? leftWidth : 0, dragOffset))
                    case .threads:
                        max(0, min(leftWidth, leftWidth + dragOffset))
                    case .swarm:
                        max(-rightWidth, min(0, -rightWidth + dragOffset))
                    }
                    let leftProgress = shift > 0 ? min(1, shift / max(1, leftWidth)) : 0
                    let screenCorner = Corner.screen > 0 ? Corner.screen : 44
                    let rightProgress = shift < 0 ? min(1, -shift / max(1, rightWidth)) : 0

                    ZStack {
                        NavigationStack {
                            ThreadsView(open: { id in
                                guard !nav.isIgnoringDrawerTap else { return }
                                nav.open(id)
                            }, newChat: {
                                guard !nav.isIgnoringDrawerTap else { return }
                                nav.startNewChat()
                            })
                        }
                        .frame(width: leftWidth)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .opacity(shift > 0 ? 1 : 0)
                        .allowsHitTesting(nav.drawer == .threads && !isDraggingDrawer)
                        .accessibilityHidden(nav.drawer != .threads)

                        NavigationStack {
                            Detail()
                        }
                        .overlay {
                            if leftProgress > 0 || nav.drawer == .threads {
                                Color.black.opacity(0.08 * leftProgress)
                                    .hitArea(.rect)
                                    .allowsHitTesting(nav.drawer == .threads)
                                    .onTapGesture {
                                        guard !nav.isIgnoringDrawerTap else { return }
                                        nav.close()
                                    }
                            }
                        }
                        // The chat slides aside as a card with the screen's own corners, so its
                        // right corners stay concentric with the screen's as it comes to rest.
                        .clipShape(DrawerCard(radius: screenCorner * leftProgress))
                        .overlay {
                            if leftProgress > 0 {
                                RoundedRectangle(cornerRadius: screenCorner * leftProgress)
                                    .stroke(Color.line.opacity(0.5 * leftProgress), lineWidth: 0.5)
                                    .allowsHitTesting(false)
                            }
                        }
                        .shadow(color: .black.opacity(0.18 * leftProgress), radius: 24)
                        .offset(x: shift)
                        .allowsHitTesting(nav.drawer == .none && !isDraggingDrawer)
                        .accessibilityHidden(nav.drawer != .none)

                        if let scopeID {
                            NavigationStack {
                                MembersView(swarmID: swarm?.id, scopeID: scopeID, current: nav.active ?? "") { member in
                                    guard !nav.isIgnoringDrawerTap, let conv = member.conversation else { return }
                                    nav.openMember(conv)
                                }
                                .toolbar(.hidden, for: .navigationBar)
                            }
                            .frame(width: rightWidth)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .offset(x: rightWidth + shift)
                            .opacity(rightProgress > 0 ? 1 : 0)
                            .allowsHitTesting(nav.drawer == .swarm && !isDraggingDrawer)
                            .accessibilityHidden(nav.drawer != .swarm)
                        }
                    }
                    .background(Color.paper)
                    .gesture(
                        DrawerPanGesture(
                            mode: .dual(
                                drawer: nav.drawer,
                                canOpenLeft: canOpenLeft,
                                canOpenRight: canOpenRight,
                                rightCloseMaxX: rightCloseMaxX
                            ),
                            onBegin: {
                                nav.beginDrawerDrag()
                                isDraggingDrawer = true
                                // In the open drawer a right swipe pops the top page while one
                                // sits on another page or the Overview; the drawer itself moves
                                // only when the chat is what lies underneath.
                                poppingPage = nav.drawer == .swarm && nav.phonePopsInDrawer
                                dismissKeyboard()
                            },
                            onChange: { tx in
                                if poppingPage {
                                    nav.phonePop = min(1, max(0, tx) / max(1, rightWidth))
                                } else {
                                    dragOffset = tx
                                }
                            },
                            onEnd: { tx, vx in
                                nav.endDrawerDrag()
                                isDraggingDrawer = false
                                if poppingPage {
                                    poppingPage = false
                                    let passed = tx > rightWidth * 0.3 || (tx > 24 && vx > 420)
                                    if passed, vx >= -100 {
                                        withAnimation(Nav.slide) { nav.phonePop = 1 } completion: {
                                            nav.finishPhonePop()
                                        }
                                    } else {
                                        withAnimation(Nav.slide) { nav.phonePop = 0 }
                                    }
                                    return
                                }
                                let activeWidth = (nav.drawer == .swarm || (nav.drawer == .none && tx < 0)) ? rightWidth : leftWidth
                                let passed = abs(tx) > activeWidth * 0.22 || (abs(tx) > 24 && abs(vx) > 420)
                                var next = nav.drawer
                                switch nav.drawer {
                                case .none:
                                    if tx > 0, canOpenLeft, passed, vx >= -100 { next = .threads }
                                    else if tx < 0, canOpenRight, passed, vx <= 100 { next = .swarm }
                                case .threads:
                                    if tx < 0, passed, vx <= 100 { next = .none }
                                case .swarm:
                                    if tx > 0, passed, vx >= -100 { next = .none }
                                }
                                // Swiping a page opened from the chat off the chat drops it.
                                let dropsPage = nav.drawer == .swarm && next == .none && nav.phoneStackOverChat
                                withAnimation(Nav.slide) {
                                    dragOffset = 0
                                    nav.drawer = next
                                } completion: {
                                    if dropsPage, nav.drawer == .none { nav.resetPhonePane() }
                                }
                            },
                            onCancel: {
                                nav.endDrawerDrag()
                                isDraggingDrawer = false
                                poppingPage = false
                                withAnimation(Nav.slide) {
                                    dragOffset = 0
                                    nav.phonePop = 0
                                }
                            }
                        )
                    )
                }
                .ignoresSafeArea([.container, .keyboard])
                .onChange(of: nav.active == nil) { _, empty in
                    if empty, nav.drawer == .swarm {
                        withAnimation(Nav.slide) { nav.drawer = .none }
                    }
                }
            } else {
#if targetEnvironment(macCatalyst)
                NavigationSplitView(columnVisibility: sidebarColumns) {
                    ThreadsView(open: { nav.open($0) }, newChat: { nav.startNewChat() }, sidebar: true)
                } detail: {
                    NavigationStack {
                        SplitDetail(active: true) { Detail() }
                    }
                }
#else
                // On iPadOS, SplitDetail wraps NavigationSplitView at window root so:
                // 1. NavigationSplitView's outer UINavigationBar (which spans its full width when
                //    the sidebar is hidden) never overlaps SwarmPane or the closed PaneSidebarToggle.
                // 2. SwarmPane and PaneSidebarToggle sit directly under the window status bar (no
                //    86pt detail nav-bar safe area), horizontally level with native top toolbar buttons.
                FrozenWhileAway(live: live) {
                    SplitDetail(active: true) {
                        NavigationSplitView(columnVisibility: sidebarColumns) {
                            ThreadsView(open: { nav.open($0) }, newChat: { nav.startNewChat() }, sidebar: true)
                        } detail: {
                            NavigationStack {
                                Detail()
                            }
                        }
                    }
                }
                // No keyboard safe area anywhere in the iPad layout; the web view makes room for a real
                // software keyboard itself (`dockedSoftwareKeyboardOverlap`). Two ways it showed up:
                // - The split view is UIKit underneath, so the chat's own `.ignoresSafeArea(.keyboard)`
                //   stops at its column and the layout here shrank the whole split view by an external
                //   keyboard's shortcut bar: the composer jumped up on focus (build 130).
                // - `FrozenWhileAway` measured its size with the shortcut bar still up as the app went
                //   away, and laid everything out that much shorter for its 0.3 s after coming back:
                //   the composer and transcript rose and dropped again (build 133).
                .ignoresSafeArea(.keyboard)
#endif
            }
        }
        .modifier(KeyboardHost())
        .environment(nav)
        .onAppear {
            nav.appModel = model
            // Screenshots: `-page memory` or `-page plugins` opens that page at launch.
            if let raw = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["page"] as? String,
               let page = Page(rawValue: raw) {
                nav.openPage(page)
            }
        }
        .onChange(of: nav.active, initial: true) { _, activeID in
            nav.appModel = model
            nav.activatePaneLayout(for: activeID, model: model)
        }
        // iPadOS resizes the scene (other orientation, narrow width) while it takes snapshots in the
        // background; following that tore the split view down and rebuilt it with the sidebar
        // hidden on every return (the user, 2026-11-25). Only an active window changes its layout.
        .onChange(of: sizeClass, initial: true) { _, size in
            if live || compact == nil { applySize(size) }
        }
        .onChange(of: scenePhase) { _, phase in
            nav.setSceneActive(phase == .active)
            guard phase == .active else { return }
            activeSince = Date()
            if compact != (sizeClass == .compact) { applySize(sizeClass) }
#if !targetEnvironment(macCatalyst)
            for delay in [0.5, 1.5] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { reassertSidebar() }
            }
#endif
        }
        .task {
            // Launch arguments for screenshots: -open <id> [-push <worker id>] [-web <url>] [-file <file:// link>] [-threads YES] [-members YES] [-settings YES] [-bugReport YES] [-say <first message of a new chat>] [-send <message to the opened chat>]
            let d = UserDefaults.standard
            if d.bool(forKey: "threads") { nav.drawer = .threads }
            if d.bool(forKey: "settings") { model.openSettings(openWindow) }
            if d.bool(forKey: "bugReport") {
                try? await Task.sleep(for: .seconds(6))
                BugReport.begin(model: model, nav: nav)
            }
            if let say = d.string(forKey: "say") {
                try? await Task.sleep(for: .seconds(2))
                nav.open(model.startNew(text: say, attachments: []))
            }
            if let id = d.string(forKey: "open") {
                try? await Task.sleep(for: .seconds(1))
                nav.open(id)
                if let text = d.string(forKey: "send") {
                    try? await Task.sleep(for: .seconds(3))
                    await model.send(id, text: text, attachments: [])
                }
                if let w = d.string(forKey: "push") {
                    try? await Task.sleep(for: .seconds(1))
                    nav.openMember(w)
                }
                if d.bool(forKey: "board") {
                    for _ in 0..<20 where activeSwarm == nil { try? await Task.sleep(for: .milliseconds(500)) }
                    nav.pane = .board
                    if !nav.split, activeSwarm != nil { nav.drawer = .swarm }
                }
                if let web = d.string(forKey: "web") {
                    for _ in 0..<10 where activeSwarm == nil && nav.active == nil { try? await Task.sleep(for: .milliseconds(300)) }
                    let scope = nav.active
                    nav.openWeb(URL(string: web), in: scope)
                }
                if d.bool(forKey: "members"), !nav.split {
                    for _ in 0..<10 where activeSwarm == nil && nav.active == nil { try? await Task.sleep(for: .milliseconds(300)) }
                    if nav.active != nil { nav.drawer = .swarm }
                }
                if let link = d.string(forKey: "file"), let url = URL(string: link) {
                    for _ in 0..<10 where nav.active == nil { try? await Task.sleep(for: .milliseconds(300)) }
                    let lines = (url.fragment ?? "").split(separator: "-").compactMap { Int($0.drop(while: { $0 == "L" })) }
                    nav.openFile(FileRef(path: url.path, lineStart: lines.first, lineEnd: lines.dropFirst().first), in: nav.active)
                }
                if let art = d.string(forKey: "artifact"), !art.isEmpty {
                    for _ in 0..<15 where model.artifacts(for: id).isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
                    nav.openArtifact(art, in: id)
                }
                if d.bool(forKey: "reel") {
                    for _ in 0..<15 where activeSwarm == nil { try? await Task.sleep(for: .milliseconds(300)) }
                    nav.openReel()
                }
            }
            // Self-check for chat switches: -cycle <id>,<id>,… opens each in turn through the drawer,
            // the way a tap in the chat list does, so a screen recording shows every frame of a switch.
            if let ids = d.string(forKey: "cycle")?.split(separator: ",").map(String.init), !ids.isEmpty {
                try? await Task.sleep(for: .seconds(4))
                for i in 0..<40 {
                    let id = ids[i % ids.count]
                    // `focus` taps the open chat's composer (keyboard up), `blur` puts the keyboard away.
                    if id == "focus" || id == "blur" {
                        if MotionProbe.enabled {
                            MotionProbe.log("cycle \(id)")
                            MotionProbe.shared.capture("\(i)-\(id)")
                        }
                        if id == "focus" {
                            nav.keys.send(.focus)
                        } else {
                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        }
                        try? await Task.sleep(for: .milliseconds(2000))
                        continue
                    }
                    // `pane:board`, `pane:overview` and `pane:<worker id>` change the right pane's
                    // page (iPad, Mac); `memory` and `plugins` open those pages.
                    if id.hasPrefix("pane:") {
                        let page = String(id.dropFirst(5))
                        if MotionProbe.enabled {
                            MotionProbe.log("cycle \(id)")
                            MotionProbe.shared.capture("\(i)-\(page)")
                        }
                        switch page {
                        case "board": nav.pane = .board
                        case "overview": nav.pane = .members
                        default: nav.openMember(page)
                        }
                        try? await Task.sleep(for: .milliseconds(2100))
                        continue
                    }
                    if !nav.split { nav.toggle() }
                    try? await Task.sleep(for: .milliseconds(900))
                    NSLog("SWARMCYCLE open %@", id)
                    if MotionProbe.enabled {
                        MotionProbe.log("cycle open \(id)")
                        MotionProbe.shared.capture("\(i)-\(id)")
                    }
                    if id == "new" { nav.startNewChat() }
                    else if let page = Page(rawValue: id) { nav.openPage(page) }
                    else { nav.open(id) }
                    // A busy main thread (as on the user's Mac) holds back WebKit's viewport update.
                    let stall = d.double(forKey: "motionStall")
                    if stall > 0 {
                        DispatchQueue.main.async {
                            DispatchQueue.main.async {
                                let end = Date().addingTimeInterval(stall / 1000)
                                while Date() < end {}
                            }
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(2100))
                }
            }
        }
#if !targetEnvironment(macCatalyst)
        .sheet(isPresented: $model.showSettings) { SettingsView().environment(model) }
#endif
        .sheet(item: Binding(get: { model.bugDraft }, set: { model.bugDraft = $0 })) { draft in
            BugReportSheet(draft: draft).environment(model)
        }
        .onReceive(NotificationCenter.default.publisher(for: .deviceShaken)) { _ in
            BugReport.begin(model: model, nav: nav)
        }
        .onChange(of: NotificationManager.shared.pendingRoute, initial: true) { _, route in
            if let route {
                handleNotificationRoute(route)
            }
        }
        .onChange(of: nav.focusedSessionID ?? nav.active, initial: true) { _, focused in
            NotificationManager.shared.updateActiveSession(focused)
        }
        .onChange(of: model.connected) { _, connected in Trace.log("connected", ["connected": connected]) }
        .onChange(of: nav.focusedSessionID) { _, focused in Trace.log("focus_chat", ["session": focused ?? ""]) }
        .onChange(of: "\(nav.pane)") { _, pane in Trace.log("pane", ["pane": pane]) }
        .onChange(of: nav.current) { _, current in
            NotificationManager.shared.recordInteraction()
            if let current, NotificationManager.shared.isAppActive {
                model.markRead(current)
            }
        }
        .onChange(of: nav.pane) { _, _ in
            NotificationManager.shared.recordInteraction()
        }
        .onChange(of: NotificationManager.shared.isAppActive) { _, active in
            guard active else { return }
            if let current = nav.current {
                model.markRead(current)
            }
            for id in model.visibleSessionIDs {
                model.markRead(id)
            }
            model.syncBadge(force: true)
            NotificationManager.shared.reconcileDelivered(sessions: model.sessions)
        }
        .preferredColorScheme(Prefs.colorScheme(appearance))
    }

    private func handleNotificationRoute(_ route: NotificationRoute) {
        NotificationManager.shared.consumePendingRoute(route.id)
        model.showSettings = false
        nav.open(route.sessionID)
        if let workerID = route.workerID, !workerID.isEmpty, workerID != route.sessionID {
            nav.openMember(workerID)
        }
        model.consumePendingNotificationDrafts()
        model.markRead(route.sessionID, force: true)
        Task {
            await model.load(route.sessionID, force: true)
            if let workerID = route.workerID, !workerID.isEmpty, workerID != route.sessionID {
                await model.load(workerID, force: true)
            }
        }
    }
}

/// The root of the detail stack: the picked conversation, or the new-chat screen.
private struct Detail: View {
    @Environment(Nav.self) private var nav
    @Environment(AppModel.self) private var model

    var body: some View {
        let _ = Perf.count("body.Detail")
        // One container, so the fade's view outlives the swap. A chat and Home share a web view,
        // which fades between them itself (`ChatWebHost.swap`); Memory and Plugins are views of
        // their own, so the column's old content fades out here.
        ZStack {
            if let page = nav.page {
                switch page {
                case .instructions: InstructionsView()
                case .plugins: PluginsView()
                }
            } else if let current = nav.current {
                ChatView(sessionID: current, sharedHost: nav.rootHost)
                    // A new conversation opened before the runner made it moves to the real one.
                    .onChange(of: model.createdNew[current]) { _, real in
                        if let real, nav.current == current { nav.open(real) }
                    }
            } else {
                HomeView(host: nav.rootHost) { nav.open($0) }
            }
        }
        .fadeSwap(nav.page)
    }
}

/// The chat as the card it becomes while the Chats drawer is open. At rest it clips nothing: the
/// stack's own box is sometimes the safe area while the chat inside covers the whole screen, and a
/// clip to that box cut the transcript off under the status bar and the composer off above the home
/// indicator (the user, build 298).
private struct DrawerCard: Shape {
    var radius: CGFloat
    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        radius > 0 ? Path(roundedRect: rect, cornerRadius: radius, style: .continuous) : Path(rect.insetBy(dx: -10_000, dy: -10_000))
    }
}
