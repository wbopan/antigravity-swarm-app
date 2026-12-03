import SwiftUI
import WebKit

// The Instructions and Plugins pages: a native header (title, toolbar buttons) over a
// web page (`Web/pages.html`) that draws everything else. The page reads the runner through `api`
// messages this host answers with the app's own API client.

@Observable @MainActor
final class PageWebHost {
    let webView: WKWebView
    /// The title of the detail the page pushed (narrow windows), nil on the list.
    var detailTitle: String?
    @ObservationIgnored var api: (() -> API)?
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var queue: [String] = []
    @ObservationIgnored private let page: String
    @ObservationIgnored private var theme = "light"
    @ObservationIgnored private let handler = PageMessageProxy()

    init(page: String) {
        self.page = page
        let config = WKWebViewConfiguration()
        config.userContentController.add(handler, name: "page")
        webView = WKWebView(frame: .zero, configuration: config)
        BugReport.watch(webView, name: page)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.alpha = 0
#if DEBUG
        webView.isInspectable = true
#endif
        handler.host = self
        if let dir = Bundle.main.url(forResource: "Web", withExtension: nil) {
            webView.loadFileURL(dir.appendingPathComponent("pages.html"), allowingReadAccessTo: dir)
        }
    }

    func setTheme(_ value: String) {
        guard value != theme else { return }
        theme = value
        run("Page.setTheme(\(Self.literal(value)))")
    }

    func command(_ name: String) { run("Page.command(\(Self.literal(name)))") }

    private func run(_ js: String) {
        guard ready else { queue.append(js); return }
        webView.evaluateJavaScript(js)
    }

    private static func literal(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
        return String(decoding: data, as: UTF8.self).dropFirst().dropLast().description
    }

    fileprivate func receive(_ body: [String: Any]) {
        switch body["op"] as? String {
        case "ready":
            let d = UserDefaults.standard
            var launch: [String: String] = [:]
            if let v = d.string(forKey: "instructionsOpen") { launch["open"] = v }
            if let v = d.string(forKey: "plugin") { launch["plugin"] = v }
            let opts: [String: Any] = ["page": page, "theme": theme, "platform": isMac ? "mac" : "ios", "launch": launch]
            let json = (try? JSONSerialization.data(withJSONObject: opts)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            ready = true
            webView.evaluateJavaScript("Page.init(\(json))")
            queue.forEach { webView.evaluateJavaScript($0) }
            queue.removeAll()
            let show: () -> Void = { [weak self] in
                guard let self, self.webView.alpha < 1 else { return }
                PageTransition.arrive(self.webView)
            }
            webView.callAsyncJavaScript("await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))",
                                        arguments: [:], in: nil, in: .page) { _ in show() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: show)
        case "api":
            guard let id = body["id"] as? Int, let path = body["path"] as? String else { return }
            request(id: id, method: body["method"] as? String ?? "GET", path: path, body: body["body"] as? [String: Any])
        case "detail":
            detailTitle = body["title"] as? String
        case "copy":
            if let t = body["text"] as? String { UIPasteboard.general.string = t }
        default:
            break
        }
    }

    private func request(id: Int, method: String, path: String, body: [String: Any]?) {
        guard let api = api?() else { reply(id, 503, "{\"error\":\"Not connected\"}"); return }
        Task {
            do {
                let text: String
                switch method {
                case "DELETE":
                    text = String(decoding: try await api.delete(path), as: UTF8.self)
                case "POST":
                    let data = try await api.post(path, body ?? [:], timeout: path.hasSuffix("/check") ? 120 : 60)
                    text = String(decoding: data, as: UTF8.self)
                default:
                    let data = try await api.data(path)
                    if body?["as"] as? String == "dataURL" {
                        let url = "data:image/png;base64," + data.base64EncodedString()
                        text = String(decoding: try JSONSerialization.data(withJSONObject: [url]), as: UTF8.self)
                            .dropFirst().dropLast().description
                    } else {
                        text = String(decoding: data, as: UTF8.self)
                    }
                }
                reply(id, 200, text)
            } catch APIError.status(let code, let message) {
                reply(id, code, Self.errorJSON(message))
            } catch {
                reply(id, 599, Self.errorJSON(error.localizedDescription))
            }
        }
    }

    private static func errorJSON(_ message: String) -> String {
        (try? JSONSerialization.data(withJSONObject: ["error": message])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    private func reply(_ id: Int, _ status: Int, _ text: String) {
        webView.callAsyncJavaScript("Page.reply(id, status, text)", arguments: ["id": id, "status": status, "text": text],
                                    in: nil, in: .page, completionHandler: nil)
    }
}

/// Holds the host weakly: the content controller keeps its message handlers alive.
private final class PageMessageProxy: NSObject, WKScriptMessageHandler {
    weak var host: PageWebHost?

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        MainActor.assumeIsolated { host?.receive(body) }
    }
}

struct PageWebView: UIViewRepresentable {
    let host: PageWebHost

    func makeUIView(context: Context) -> WKWebView { host.webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

/// What the pages' web content paints under the header, so the bar and the page meet without a seam.
extension Color {
    static let pageList = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.118, alpha: 1) : .white })
    static let pageGroup = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? .black : UIColor(red: 0.949, green: 0.949, blue: 0.969, alpha: 1) })
}

/// A page's title, and on iPhone the button that brings out the chat list, or Back from a detail.
struct PageChrome: ViewModifier {
    @Environment(Nav.self) private var nav
    let title: String
    var back: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(back != nil)
            .toolbar {
                if let back {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: back) { RoundIcon(symbol: "chevron.left") }
                            .buttonBorderShape(.circle)
                            .accessibilityLabel("Back")
                    }
                } else if nav.hasDrawer {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { nav.toggle() } label: { RoundIcon(symbol: RoundIcon.chats) }
                            .buttonBorderShape(.circle)
                            .accessibilityLabel("Chats")
                    }
                }
            }
    }
}

/// Instructions: the global instructions every chat and worker gets (AGENTS.md) and agy's rule files.
struct InstructionsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var host = PageWebHost(page: "instructions")

    var body: some View {
        let pushed = host.detailTitle != nil
        PageWebView(host: host)
            .background(sizeClass == .compact ? Color.pageGroup : Color.pageList)
            .modifier(PageChrome(title: host.detailTitle ?? "Instructions", back: pushed ? { host.command("back") } : nil))
            .toolbar {
                if !pushed {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button("New Rule", systemImage: "plus") { host.command("new") }
                    }
                }
            }
            .onAppear {
                host.api = { [model] in model.api }
                host.setTheme(colorScheme == .dark ? "dark" : "light")
            }
            .onChange(of: colorScheme) { _, c in host.setTheme(c == .dark ? "dark" : "light") }
    }
}

/// Plugins: every installed plugin with a live check, its tools' calls, latency and returned tokens,
/// and what it contains.
struct PluginsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var host = PageWebHost(page: "plugins")

    var body: some View {
        let pushed = host.detailTitle != nil
        PageWebView(host: host)
            .background(sizeClass == .compact ? Color.pageGroup : Color.pageList)
            .modifier(PageChrome(title: host.detailTitle ?? "Plugins", back: pushed ? { host.command("back") } : nil))
            .toolbar {
                if !pushed {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button("Search Plugins", systemImage: "magnifyingglass") { host.command("search") }
                        Button("Run All Checks", systemImage: "arrow.clockwise") { host.command("checkAll") }
                    }
                }
            }
            .onAppear {
                host.api = { [model] in model.api }
                host.setTheme(colorScheme == .dark ? "dark" : "light")
            }
            .onChange(of: colorScheme) { _, c in host.setTheme(c == .dark ? "dark" : "light") }
    }
}
