import SwiftUI

@main
struct SwarmApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var wentToBackground = false

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .onAppear { model.start() }
        }
        .commands {
            // The Mac's Swarm > Settings… (⌘,), and New Chat in the File menu comes from the list's ⌘N.
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { model.showSettings = true }.keyboardShortcut(",", modifiers: .command)
            }
            SwarmCommands(model: model)
        }
        .onChange(of: scenePhase) { _, phase in
            Telemetry.log("phase", ["phase": "\(phase)", "connected": model.connected])
            if phase != .active { Telemetry.shared.flush() }
            // The stream does not survive the background on iPhone, but it only notices after its
            // 60 s idle timeout (telemetry: 36 of 40 iPhone disconnects came right after a return).
            // So reconnect at once on every return from the background.
            if phase == .background { wentToBackground = true }
            if phase == .active, wentToBackground || !model.connected {
                wentToBackground = false
                model.restart()
            }
        }
    }
}

/// Where the app is: which conversation is the root of the detail stack, what is pushed on it,
/// and whether the chat list drawer is out. One stable object in the environment, so views that
/// navigate do not depend on closures that differ on every render.
@Observable @MainActor
final class Nav {
    var current: String?
    var path: [Route] = [] {
        didSet {
            if !keepForward { forward = [] }
            keepForward = false
        }
    }
    /// Where ⌘] goes: what ⌘[ came back from.
    var forward: [Route] = []
    @ObservationIgnored var keepForward = false
    let keys = Keys()
    /// Mac: the step shown over the whole window (a sheet there cannot be clicked closed).
    var step: StepRef?
    /// Persistent web view for the root detail area (Home and root chats) so switching threads never reloads.
    @ObservationIgnored let rootHost = ChatWebHost()
    /// Pre-warmed web view reused by the first pushed worker conversation to eliminate WKWebView cold start.
    @ObservationIgnored let workerHost = ChatWebHost()
    var showThreads = false
    /// False where the chat list is always visible (iPad, Mac).
    var hasDrawer = false

    /// iPad and Mac: a swarm's members sit in a pane beside the conversation instead of a sheet.
    var split = false
    var showPane = true
    var pane: Pane = .members
    /// The pane's width, the same for the list, the board and a member's chat; dragged by its edge.
    var paneWidth: CGFloat = {
        let w = UserDefaults.standard.double(forKey: "paneWidth")
        return w > 0 ? w : 400
    }() {
        didSet { UserDefaults.standard.set(Double(paneWidth), forKey: "paneWidth") }
    }

    /// Keeps the pane between 300 pt and what leaves the conversation at least 380 pt.
    static func clampPane(_ w: CGFloat, in total: CGFloat) -> CGFloat {
        max(300, min(w, max(300, total - 380), 720))
    }
    /// The member conversation open in the pane, on its own web view so the main chat never reloads.
    @ObservationIgnored let paneHost = ChatWebHost()

    enum Pane: Hashable {
        case members, board
        case member(String)
    }

    var paneMember: String? {
        if case .member(let id) = pane { return id }
        return nil
    }

    /// Opens a member beside the conversation; the conversation itself goes back to the list.
    func showMember(_ conversation: String) {
        withAnimation(.snappy(duration: 0.25)) {
            pane = conversation == current ? .members : .member(conversation)
            showPane = true
        }
    }

    func togglePane() {
        withAnimation(.snappy(duration: 0.25)) { showPane.toggle() }
    }

    /// Swaps the pane's member into the main column; the pane goes back to the list.
    func promote() {
        guard let id = paneMember else { return }
        path = [.session(id)]
        pane = .members
    }

    func open(_ id: String) {
        path = []
        if id != current { pane = .members }
        current = id
    }

    func home() {
        path = []
        current = nil
    }

    func toggle() {
        withAnimation(.snappy(duration: 0.28)) { showThreads.toggle() }
    }

    func close() {
        withAnimation(.snappy(duration: 0.28)) { showThreads = false }
    }
}

enum Route: Hashable {
    case session(String)
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var nav = Nav()
    // The drag offset springs back with the same animation that opens or closes the drawer, so the
    // two move together; an unanimated reset made the drawer jump back and replay the whole slide.
    @GestureState(resetTransaction: Transaction(animation: .snappy(duration: 0.28))) private var drag: CGFloat = 0

    var body: some View {
        @Bindable var nav = nav
        @Bindable var model = model
        @Bindable var keys = nav.keys
        Group {
            if sizeClass == .compact {
                // iPhone: the chat list is a drawer under the conversation; swipe right or tap the menu to pull it out.
                GeometryReader { geo in
                    let width = min((geo.size.width + geo.safeAreaInsets.leading + geo.safeAreaInsets.trailing) * 0.84, 360)
                    let shift = max(0, min(width, (nav.showThreads ? width : 0) + drag))
                    ZStack(alignment: .leading) {
                        NavigationStack {
                            ThreadsView(selection: nav.current, open: { id in
                                nav.open(id)
                                nav.close()
                            }, newChat: {
                                nav.home()
                                nav.close()
                            })
                        }
                        .frame(width: width)
                        .opacity(shift > 0 ? 1 : 0)
                        NavigationStack(path: $nav.path) {
                            Detail()
                                .navigationDestination(for: Route.self) { destination($0) }
                        }
                        .overlay {
                            if nav.showThreads { Color.black.opacity(0.001).onTapGesture { nav.close() } }
                        }
                        .clipShape(.rect(cornerRadius: shift > 0 ? 44 : 0))
                        .shadow(color: .black.opacity(shift > 0 ? 0.18 : 0), radius: 24)
                        .offset(x: shift)
                    }
                    .background(Color.paper)
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 24)
                            .updating($drag) { g, state, _ in
                                let fromEdgeOrOpen = nav.showThreads || g.startLocation.x < 32
                                guard nav.path.isEmpty, fromEdgeOrOpen,
                                      abs(g.translation.width) > abs(g.translation.height) * 1.5 else { return }
                                state = g.translation.width
                            }
                            .onEnded { g in
                                let fromEdgeOrOpen = nav.showThreads || g.startLocation.x < 32
                                let far = abs(g.translation.width) > 70 && abs(g.translation.width) > abs(g.translation.height) * 1.5
                                guard nav.path.isEmpty, fromEdgeOrOpen, far else { return }
                                withAnimation(.snappy(duration: 0.28)) {
                                    nav.showThreads = g.translation.width > 0
                                }
                            }
                    )
                }
                .ignoresSafeArea()
            } else {
                NavigationSplitView(columnVisibility: $keys.columns) {
                    ThreadsView(selection: nav.current, open: { nav.open($0) }, newChat: { nav.home() }, sidebar: true)
                } detail: {
                    // The pane goes inside each level of the stack: on the Mac a pushed conversation
                    // replaces the whole detail column, so a pane wrapped around the stack would vanish.
                    NavigationStack(path: $nav.path) {
                        SplitDetail(active: nav.path.isEmpty) { Detail() }
                            .navigationDestination(for: Route.self) { route in
                                SplitDetail(active: nav.path.last == route) { destination(route) }
                            }
                    }
                }
            }
        }
        .modifier(KeyboardHost())
        .environment(nav)
        .onChange(of: sizeClass, initial: true) { _, size in
            nav.hasDrawer = size == .compact
            nav.split = size != .compact
        }
        .task {
            // Launch arguments for screenshots: -open <id> [-push <worker id>] [-threads YES] [-settings YES] [-say <first message of a new chat>]
            let d = UserDefaults.standard
            if d.bool(forKey: "threads") { nav.showThreads = true }
            if d.bool(forKey: "settings") { model.showSettings = true }
            if let say = d.string(forKey: "say") {
                try? await Task.sleep(for: .seconds(2))
                do { nav.open(try await model.create(text: say, attachments: [])) } catch { NSLog("SWARMSAY %@", "\(error)") }
            }
            if let id = d.string(forKey: "open") {
                try? await Task.sleep(for: .seconds(1))
                nav.open(id)
                if let w = d.string(forKey: "push") {
                    try? await Task.sleep(for: .seconds(1))
                    if nav.split { nav.showMember(w) } else { nav.path.append(.session(w)) }
                }
                if d.bool(forKey: "board") { nav.pane = .board }
            }
        }
        .sheet(isPresented: $model.showSettings) { SettingsView().environment(model).sheetSize() }
    }

    @ViewBuilder
    private func destination(_ route: Route) -> some View {
        switch route {
        case .session(let id):
            let host = (nav.path.first == route) ? nav.workerHost : nil
            ChatView(sessionID: id, path: $nav.path, sharedHost: host)
        }
    }
}

/// The root of the detail stack: the picked conversation, or the new-chat screen.
private struct Detail: View {
    @Environment(Nav.self) private var nav

    var body: some View {
        @Bindable var nav = nav
        if let current = nav.current {
            ChatView(sessionID: current, path: $nav.path, sharedHost: nav.rootHost)
        } else {
            HomeView(host: nav.rootHost) { nav.open($0) }
        }
    }
}
