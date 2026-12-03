import SwiftUI
import WebKit

// Persisted web pages per conversation scope (`Nav.tabs` + `Nav.webTabs`) with an LRU pool
// (`Nav.livePages`) keeping up to 4 `WebPage` instances alive across Overview <-> Webpage transitions.
//
// A localhost address is a server on the work Mac (the machine the runner runs on): it opens through
// the Hub's ports site, which keeps the machine, port and sign-in in cookies, so such a tab gets
// a cookie store of its own and `url` keeps showing the localhost address. A `file://` address
// (an HTML file on the work Mac) opens the same way, from the runner's `/v1/fs/<path>`, so the page's
// relative files load; inside any such page the Hub turns other localhost addresses into
// `/__port/<port>/…` on the same site (`apps/host-hub/src/portlinks.ts`).

@Observable @MainActor
final class WebTab: Identifiable {
    let id: UUID
    var url: URL?
    var title: String
    @ObservationIgnored private var made: WebPage?
    /// Bumped when the page is made again in another cookie store.
    private var version = 0
    /// The runner's host while this tab holds a localhost page or file from that Mac.
    @ObservationIgnored private(set) var localHost: String?
    @ObservationIgnored private var madeLocal = false

    /// The page as it last looked on screen, shown over the web view while it comes back (a
    /// re-attached page repaints, a dropped or cold page loads) so switching chats never shows a
    /// white or half-loaded pane. Kept on disk so it also covers the first load after a relaunch.
    private(set) var shot: UIImage?
    @ObservationIgnored private var shotLoaded = false
    /// Where the page was scrolled when `shot` was taken, restored after a cold load.
    @ObservationIgnored var scrollY: Double = 0
    @ObservationIgnored private var lastCapturedURL: URL?
    @ObservationIgnored private var lastCapturedScrollY: Double = -1
    /// When the page last left the screen; a page away longer than `staleAfter` reloads behind
    /// its snapshot when it comes back.
    @ObservationIgnored var hiddenSince: Date?
    static let staleAfter: TimeInterval = 300

    private static let shotCache: NSCache<NSUUID, UIImage> = {
        let cache = NSCache<NSUUID, UIImage>()
        cache.countLimit = 24
        return cache
    }()

    init(id: UUID = UUID(), url: URL?, title: String = "", scrollY: Double = 0) {
        self.id = id
        self.url = url
        self.title = title
        self.scrollY = scrollY
    }

    /// The decoded snapshot in memory (never performs synchronous disk I/O during SwiftUI body evaluation).
    var snapshot: UIImage? {
        shot ?? Self.shotCache.object(forKey: id as NSUUID)
    }

    /// Loads the persisted snapshot from disk off the main thread on first demand.
    func loadSnapshotIfNeeded() {
        guard !shotLoaded else { return }
        shotLoaded = true
        if let cached = Self.shotCache.object(forKey: id as NSUUID) {
            if shot == nil { shot = cached }
            return
        }
        let file = shotFile
        let tabID = id
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let data = try? Data(contentsOf: file), let image = UIImage(data: data) else { return }
            await MainActor.run {
                Self.shotCache.setObject(image, forKey: tabID as NSUUID)
                guard let self, self.shot == nil else { return }
                self.shot = image
            }
        }
    }

    private static let shotDir: URL = {
        let dir = URL.cachesDirectory.appending(path: "PageShots", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    private var shotFile: URL { Self.shotDir.appending(path: "\(id.uuidString).jpg") }

    /// Takes the snapshot of the page as it is on screen now. Only call it while the page is in
    /// the window (a detached web view renders blank). When `force` is false, skips if URL and
    /// scroll position have not changed since the last capture.
    func capture(force: Bool = true) {
        guard let made, !made.isLoading, let webView = Self.backingWebView(of: made),
              webView.window != nil, webView.bounds.width > 40, webView.bounds.height > 40 else { return }
        let currentURL = made.url
        if !force {
            Task { [weak self] in
                let y = (try? await made.callJavaScript("return window.scrollY || 0", contentWorld: .defaultClient) as? Double) ?? self?.scrollY ?? 0
                guard let self else { return }
                self.scrollY = y
                if currentURL == self.lastCapturedURL, abs(y - self.lastCapturedScrollY) < 1, self.shot != nil {
                    return
                }
                self.takeSnapshotNow(made: made, currentURL: currentURL, scrollY: y)
            }
            return
        }
        takeSnapshotNow(made: made, currentURL: currentURL, scrollY: scrollY)
        Task { [weak self] in
            if let y = try? await made.callJavaScript("return window.scrollY || 0", contentWorld: .defaultClient) as? Double {
                self?.scrollY = y
                self?.lastCapturedScrollY = y
            }
        }
    }

    private func takeSnapshotNow(made: WebPage, currentURL: URL?, scrollY: Double) {
        guard !made.isLoading, let webView = Self.backingWebView(of: made),
              webView.window != nil, webView.bounds.width > 40, webView.bounds.height > 40 else { return }
        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = false
        webView.takeSnapshot(with: config) { [weak self] image, _ in
            guard let self, let image else { return }
            self.shot = image
            self.shotLoaded = true
            self.lastCapturedURL = currentURL
            self.lastCapturedScrollY = scrollY
            Self.shotCache.setObject(image, forKey: self.id as NSUUID)
            let file = self.shotFile
            Task.detached(priority: .utility) {
                if let data = image.jpegData(compressionQuality: 0.75) { try? data.write(to: file, options: .atomic) }
            }
        }
    }

    /// Removes the snapshot file when the tab is closed.
    func forgetSnapshot() {
        shot = nil
        shotLoaded = false
        lastCapturedURL = nil
        lastCapturedScrollY = -1
        Self.shotCache.removeObject(forKey: id as NSUUID)
        try? FileManager.default.removeItem(at: shotFile)
    }

    /// Whether the page has painted since it was put on screen: two animation frames run only
    /// while WebKit is rendering it. Gives up after `limit`.
    func painted(limit: Duration = .milliseconds(1500)) async {
        guard let made else { return }
        let done = Flag()
        Task {
            _ = try? await made.callJavaScript(
                "await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))); return 1",
                contentWorld: .defaultClient
            )
            done.set = true
        }
        let clock = ContinuousClock()
        let end = clock.now + limit
        while !done.set, clock.now < end, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(30))
        }
    }

    @MainActor private final class Flag { var set = false }

    var page: WebPage {
        _ = version
        if let made { return made }
        madeLocal = Self.isLocal(url)
        let page = makePage(local: madeLocal)
        if let url { page.load(URLRequest(url: loadURL(url))) }
        made = page
        return page
    }

    /// Goes to an address typed or picked for this tab.
    func open(_ url: URL) {
        self.url = url
        let local = Self.isLocal(url)
        if let made, madeLocal == local {
            made.load(URLRequest(url: loadURL(url)))
            return
        }
        made = nil
        version += 1
    }

    private func makePage(local: Bool) -> WebPage {
        var config = WebPage.Configuration()
        if local {
            config.websiteDataStore = WKWebsiteDataStore(forIdentifier: id)
#if targetEnvironment(macCatalyst)
            let platform = "mac"
#else
            let platform = "ios"
#endif
            let script = WKUserScript(
                source: """
                (function(){
                  function apply(){
                    var r = document.documentElement;
                    if (!r) return;
                    r.dataset.agentix = "1";
                    r.dataset.platform = "\(platform)";
                  }
                  apply();
                  if (!document.documentElement) document.addEventListener("DOMContentLoaded", apply, { once: true });
                })();
                """,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
            config.userContentController.addUserScript(script)
        }
        let page = WebPage(configuration: config)
        if local { Self.enableSystemAppearance(on: page) }
        return page
    }

    /// Enables `-apple-visual-effect: -apple-system-glass-material` on `WebPage`'s underlying
    /// `WKWebView` for trusted local (`ports.example.com`) pages only.
    private static func enableSystemAppearance(on page: WebPage) {
        _ = page.customUserAgent
        guard let webView = backingWebView(of: page) else { return }
        let prefs = webView.configuration.preferences
        let selector = NSSelectorFromString("_setUseSystemAppearance:")
        guard prefs.responds(to: selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(prefs.method(for: selector), to: Setter.self)(prefs, selector, true)
    }

    private static func backingWebView(of page: WebPage) -> WKWebView? {
        for child in Mirror(reflecting: page).children {
            if let wv = child.value as? WKWebView { return wv }
            let mirror = Mirror(reflecting: child.value)
            if mirror.displayStyle == .optional, let wv = mirror.children.first?.value as? WKWebView {
                return wv
            }
        }
        return nil
    }

    /// What the page loads for `url`: a localhost address on the runner's host, a file from the runner.
    private func loadURL(_ url: URL) -> URL {
        guard Self.isLocal(url), let runner = URLComponents(string: API.configuredBase), let host = runner.host else {
            localHost = nil
            return url
        }
        localHost = host
        if url.isFileURL {
            var c = runner
            c.percentEncodedPath = (runner.percentEncodedPath.hasSuffix("/") ? String(runner.percentEncodedPath.dropLast()) : runner.percentEncodedPath)
                + "/v1/fs" + url.path(percentEncoded: true)
            let token = API.configuredToken
            c.queryItems = token.isEmpty ? nil : [URLQueryItem(name: "token", value: token)]
            return c.url ?? url
        }
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        c?.host = host
        return c?.url ?? url
    }

    /// The address to show for what the page has loaded: a page on the runner's host as its
    /// localhost address, a file from the runner as its `file://` address.
    func shown(_ loaded: URL) -> URL? {
        guard let localHost, loaded.host() == localHost else { return loaded }
        let path = loaded.path(percentEncoded: true)
        if let runner = URLComponents(string: API.configuredBase), loaded.port == runner.port, path.hasPrefix("/v1/fs/") {
            let raw = String(path.dropFirst(6))
            return URL(fileURLWithPath: raw.removingPercentEncoding ?? raw)
        }
        var c = URLComponents(url: loaded, resolvingAgainstBaseURL: false)
        c?.host = "localhost"
        return c?.url
    }

    var browserURL: URL? { url.map(loadURL) }

    /// A server or file on the runner's Mac: a localhost address or a `file://` link.
    static func isLocal(_ url: URL?) -> Bool {
        guard let url else { return false }
        if url.isFileURL { return true }
        return ["http", "https"].contains(url.scheme ?? "")
            && ["localhost", "127.0.0.1", "::1", "0.0.0.0"].contains(url.host() ?? "")
    }

    var isLive: Bool { made != nil }
    func drop() { made = nil }
    /// Starts loading the page off screen, so its chat opens on a page that is already there.
    func warm() { _ = page }

    var name: String {
        if !title.isEmpty { return title }
        if let url, url.isFileURL { return url.lastPathComponent }
        if let host = url?.host() {
            if let port = url?.port { return "\(host):\(port)" }
            return host
        }
        return "New Page"
    }

    /// What the address field shows: the address without its scheme.
    var address: String {
        guard let url else { return "" }
        if url.isFileURL { return url.path }
        var s = url.absoluteString
        for prefix in ["https://", "http://"] where s.hasPrefix(prefix) { s = String(s.dropFirst(prefix.count)) }
        if url.path() == "/", url.query() == nil, s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// What was typed into the address field, as an address: a host gets a scheme (plain http for
    /// localhost and bare IPs), anything else is a web search.
    static func address(_ typed: String) -> URL? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let url = URL(string: text), let scheme = url.scheme, ["http", "https"].contains(scheme), url.host() != nil { return url }
        if let url = URL(string: text), url.isFileURL { return url }
        if text.hasPrefix("/") { return URL(fileURLWithPath: text) }
        let host = text.split(separator: "/").first.map(String.init) ?? text
        let local = host.hasPrefix("localhost") || host.hasPrefix("127.") || host.first?.isNumber == true
        if !text.contains(" "), local || host.contains(".") {
            return URL(string: (local ? "http://" : "https://") + text)
        }
        var search = URLComponents(string: "https://www.google.com/search")!
        search.queryItems = [URLQueryItem(name: "q", value: text)]
        return search.url
    }
}

private struct SavedTabs: Codable {
    var tabs: [String: [Nav.Pane]]
    var web: [String: SavedWeb]
}

private struct SavedWeb: Codable {
    var url: URL?
    var title: String
    var scrollY: Double?
}

extension Nav {
    /// At most this many web pages stay loaded; the rest reload (behind their snapshot) when
    /// picked again. Each chat keeps its own pages, so the pool spans several chats.
#if targetEnvironment(macCatalyst)
    static let livePages = 10
#else
    static let livePages = 6
#endif

    static func loadTabs() -> (tabs: [String: [Pane]], web: [UUID: WebTab]) {
        guard let data = UserDefaults.standard.data(forKey: "paneTabs"),
              let saved = try? JSONDecoder().decode(SavedTabs.self, from: data) else { return ([:], [:]) }
        var web: [UUID: WebTab] = [:]
        for (key, value) in saved.web {
            guard let id = UUID(uuidString: key) else { continue }
            web[id] = WebTab(id: id, url: value.url, title: value.title, scrollY: value.scrollY ?? 0)
        }
        let tabs = saved.tabs.mapValues { list in
            list.filter {
                if case .web(let id) = $0 { return web[id] != nil }
                return false
            }
        }
        return (tabs, web)
    }

    func saveTabs() {
        let saved = SavedTabs(
            tabs: tabs.filter { !$0.value.isEmpty },
            web: Dictionary(uniqueKeysWithValues: webTabs.map { ($0.key.uuidString, SavedWeb(url: $0.value.url, title: $0.value.title, scrollY: $0.value.scrollY > 0 ? $0.value.scrollY : nil)) })
        )
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: "paneTabs") }
    }

    /// Stored pane entries for a conversation/swarm scope.
    func tabs(in scope: String) -> [Pane] { tabs[scope] ?? [] }

    /// Open webpages in order for a conversation/swarm scope.
    func webTabs(in scope: String) -> [WebTab] {
        tabs(in: scope).compactMap { entry in
            if case .web(let id) = entry { return webTabs[id] }
            return nil
        }
    }

    /// Opens a link in the built-in browser: right pane beside any conversation (Swarm or single chat)
    /// on iPad and Mac, the right drawer on iPhone, and external browser only when no conversation scope exists.
    func openWeb(_ url: URL?, in scope: String?) {
        if scope == nil {
            if let url = WebTab(url: url).browserURL { UIApplication.shared.open(url) }
            return
        }
        if let url, let scope, let existing = tabs(in: scope).first(where: { tab in
            if case .web(let id) = tab { return webTabs[id]?.url == url }
            return false
        }), case .web(let id) = existing {
            show(id)
            return
        }
        let tab = WebTab(url: url)
        webTabs[tab.id] = tab
        if let scope { tabs[scope, default: []].append(.web(tab.id)) }
        saveTabs()
        show(tab.id)
    }

    /// Brings a web tab forward: in the right pane on iPad/Mac, or in the right drawer on iPhone.
    func show(_ id: UUID) {
        touch(id)
        if split {
            pane = .web(id)
            showPane = true
        } else {
            phoneOpen(.web(id))
        }
    }

    /// Closes a webpage entry in `scope` and returns to Overview when it was active.
    func closeTab(_ tab: Pane, in scope: String) {
        var list = tabs(in: scope)
        if let i = list.firstIndex(of: tab) {
            list.remove(at: i)
            tabs[scope] = list
        }
        if !split, phoneStack.contains(tab) {
            // iPhone: the page slides off first and goes once it is off screen.
            if phoneStack.last == tab {
                phoneBack { [weak self] in self?.dropTab(tab) }
                return
            }
            phoneStack.removeAll { $0 == tab }
        } else if pane == tab {
            closeContent()
        }
        dropTab(tab)
    }

    private func dropTab(_ tab: Pane) {
        if case .web(let id) = tab {
            webTabs[id]?.forgetSnapshot()
            webTabs[id] = nil
            livePages.removeAll { $0 == id }
            // A localhost tab's own cookie store goes with it, once its page is gone.
            Task {
                try? await Task.sleep(for: .seconds(2))
                try? await WKWebsiteDataStore.remove(forIdentifier: id)
            }
        }
        saveTabs()
    }

    /// Keeps the most recently shown pages loaded and lets the oldest off-screen page go.
    func touch(_ id: UUID) {
        livePages.removeAll { $0 == id }
        livePages.append(id)
        while livePages.count > Self.livePages {
            guard let evictIdx = livePages.firstIndex(where: { old in
                old != id && pane != .web(old) && agentPane != .web(old) && !phoneStack.contains(.web(old))
            }) else { break }
            let old = livePages.remove(at: evictIdx)
            webTabs[old]?.drop()
        }
    }
}

// MARK: - Embedded WebView

/// The web page itself, keeping its tab's title and address up to date.
///
/// Coming back to a page (another chat, the Overview, a relaunch) shows its last snapshot at once
/// and lifts it only when the web view has painted: a page that stayed loaded repaints in a frame
/// or two, a dropped or cold page loads (and scrolls back) under the snapshot, and a page away
/// longer than `WebTab.staleAfter` reloads under it, so the pane is never white or visibly old.
struct PageView: View {
    @Environment(Nav.self) private var nav
    let tab: WebTab
    @State private var covered = true

    var body: some View {
        let page = tab.page
        WebView(page)
            // iPhone: a swipe from the left edge goes back to the drawer page under this one; the
            // page's own history is on the bottom bar.
            .webViewBackForwardNavigationGestures(nav.split ? .enabled : .disabled)
            .overlay(alignment: .top) {
                if covered, let shot = tab.snapshot {
                    GeometryReader { geo in
                        Image(uiImage: shot)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                            .clipped()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .onChange(of: page.title, initial: true) { _, title in
                guard !title.isEmpty, title != tab.title else { return }
                tab.title = title
                nav.saveTabs()
            }
            .onChange(of: page.url, initial: true) { _, loaded in
                guard let loaded, let url = tab.shown(loaded), url != tab.url else { return }
                tab.url = url
                nav.saveTabs()
            }
            .onChange(of: page.isLoading) { _, loading in
                // A finished navigation is what the page looks like now.
                if !loading, !covered {
                    Task {
                        try? await Task.sleep(for: .milliseconds(600))
                        tab.capture(force: true)
                    }
                }
            }
            .onAppear { tab.loadSnapshotIfNeeded() }
            .task(id: tab.id) { await reveal(page) }
            .onDisappear {
                tab.capture(force: true)
                tab.hiddenSince = .now
            }
    }

    private func reveal(_ page: WebPage) async {
        tab.loadSnapshotIfNeeded()
        let cold = page.isLoading
        if !cold, let since = tab.hiddenSince, Date.now.timeIntervalSince(since) > WebTab.staleAfter, tab.url != nil {
            page.reload()
        }
        tab.hiddenSince = nil
        let clock = ContinuousClock()
        let end = clock.now + .seconds(10)
        // Wait for a load to have started and finished (a reload flips isLoading a moment later).
        try? await Task.sleep(for: .milliseconds(60))
        while page.isLoading, clock.now < end, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if cold, tab.scrollY > 0 {
            _ = try? await page.callJavaScript("window.scrollTo(0, y)", arguments: ["y": tab.scrollY], contentWorld: .defaultClient)
        }
        await tab.painted()
        guard !Task.isCancelled else { return }
        withAnimation(Motion.arrive) { covered = false }
        // Keep the snapshot current while the page is on screen (skipping unchanged views).
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled { tab.capture(force: false) }
        }
    }
}

// MARK: - iPhone: Desktop Cover Host & the drawer's web page

/// iPhone: a web page in the right drawer, under the single-row Safari glass capsule top bar, with
/// back, forward, share and new page along the bottom.
struct PhoneWebPage: View {
    @Environment(Nav.self) private var nav
    let tab: WebTab
    var scopeID: String? = nil

    var body: some View {
        let page = tab.page
        VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Button {
                        nav.phoneBack()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: PaneSafariBar.iconSize, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: PaneSafariBar.circleSize, height: PaneSafariBar.circleSize)
                            .glassControl(.circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back")

                    SafariAddressCapsule(
                        tab: tab,
                        scopeID: scopeID,
                        compact: true,
                        onClose: {
                            if let scopeID { nav.closeTab(.web(tab.id), in: scopeID) }
                        }
                    )

                    Menu {
                        if let url = tab.url {
                            Button {
                                if let open = tab.browserURL { UIApplication.shared.open(open) }
                            } label: {
                                Label("Open in Browser", systemImage: "arrow.up.right.square")
                            }
                            Button {
                                UIPasteboard.general.url = url
                            } label: {
                                Label("Copy Link", systemImage: "link")
                            }
                            Divider()
                        }
                        Button {
                            nav.openWeb(nil, in: scopeID)
                        } label: {
                            Label("New Web Page", systemImage: "plus")
                        }
                        if let scopeID {
                            Button(role: .destructive) {
                                nav.closeTab(.web(tab.id), in: scopeID)
                            } label: {
                                Label("Close Webpage", systemImage: "xmark")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: PaneSafariBar.iconSize, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: PaneSafariBar.circleSize, height: PaneSafariBar.circleSize)
                            .glassControl(.circle)
                    }
                    .modifier(QuietMenu())
                    .accessibilityLabel("Page Actions")
                }
                .padding(.horizontal, MembersView.topBarHorizontalPad)
                .padding(.top, MembersView.topBarTopPad)
                .padding(.bottom, MembersView.topBarBottomPad)
                .background(Color.paper.ignoresSafeArea(.container, edges: .top))

                PageView(tab: tab)
                    .overlay {
                        if tab.url == nil {
                            Color.paper.allowsHitTesting(false)
                        }
                    }
                    .id(tab.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                bottomBar(page)
        }
        .background(Color.paper)
    }

    private func bottomBar(_ page: WebPage) -> some View {
        HStack(spacing: 12) {
            barButton("chevron.backward", "Previous Page") {
                if let item = page.backForwardList.backList.last { page.load(item) }
            }
            .disabled(page.backForwardList.backList.isEmpty)
            barButton("chevron.forward", "Next Page") {
                if let item = page.backForwardList.forwardList.first { page.load(item) }
            }
            .disabled(page.backForwardList.forwardList.isEmpty)
            Spacer()
            if let url = tab.url {
                ShareLink(item: url) { barIcon("square.and.arrow.up") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Share")
            }
            Spacer()
            barButton("plus", "New Web Page") { nav.openWeb(nil, in: scopeID) }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 2)
        .background(Color.paper.ignoresSafeArea(.container, edges: .bottom))
    }

    private func barButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { barIcon(symbol) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
    }

    private func barIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: PaneSafariBar.iconSize, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(width: PaneSafariBar.circleSize, height: PaneSafariBar.circleSize)
            .glassControl(.circle)
    }
}
