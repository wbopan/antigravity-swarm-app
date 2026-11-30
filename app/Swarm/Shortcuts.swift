import SwiftUI
import UIKit

// The keyboard: one table of shortcuts feeds the Mac menu bar, the iPad's ⌘ overlay and menu bar,
// and the ⌘/ panel. Each action is carried out on the window's `Nav`.

/// Everything one shortcut is: what it does, its keys, and where it shows.
struct Shortcut: Identifiable {
    enum Group: String, CaseIterable {
        case general = "General", chats = "Chats", swarm = "Swarm", message = "Message", conversation = "Conversation"
    }

    let id: String
    let title: String
    let group: Group
    let key: KeyEquivalent
    let modifiers: EventModifiers
    /// Shown in the panel in place of the keys, for a range (⌘1…9) or keys no menu item carries (⏎).
    var label: String?

    var glyphs: String {
        if let label { return label }
        var s = ""
        if modifiers.contains(.control) { s += "⌃" }
        if modifiers.contains(.option) { s += "⌥" }
        if modifiers.contains(.shift) { s += "⇧" }
        if modifiers.contains(.command) { s += "⌘" }
        return s + Self.glyph(key)
    }

    private static func glyph(_ key: KeyEquivalent) -> String {
        switch key {
        case .return: "⏎"
        case .escape: "esc"
        case .upArrow: "↑"
        case .downArrow: "↓"
        case .leftArrow: "←"
        case .rightArrow: "→"
        case .tab: "⇥"
        default: String(key.character).uppercased()
        }
    }

    private init(_ id: String, _ title: String, _ group: Group, _ key: KeyEquivalent, _ modifiers: EventModifiers = .command, label: String? = nil) {
        self.id = id
        self.title = title
        self.group = group
        self.key = key
        self.modifiers = modifiers
        self.label = label
    }

    static let newChat = Self("newChat", "New Chat", .general, "n")
    static let quickOpen = Self("quickOpen", "Quick Open", .general, "k")
    static let searchChats = Self("searchChats", "Search Chats", .general, "f", [.command, .option])
    static let chatList = Self("chatList", "Chat List", .general, "b")
    static let members = Self("members", "Members", .general, "i", [.command, .option])
    static let details = Self("details", "Details", .general, "i")
    static let messageBox = Self("messageBox", "Message Box", .general, "l")
    static let panel = Self("panel", "Keyboard Shortcuts", .general, "/")
    static let settings = Self("settings", "Settings", .general, ",")

    static let nextChat = Self("nextChat", "Next Chat", .chats, "]", [.command, .shift])
    static let previousChat = Self("previousChat", "Previous Chat", .chats, "[", [.command, .shift])
    static let chatN = Self("chatN", "Chat 1…9", .chats, "1", label: "⌘1…9")
    static let back = Self("back", "Back", .chats, "[")
    static let forward = Self("forward", "Forward", .chats, "]")
    static let pin = Self("pin", "Pin", .chats, "p", [.command, .option])
    static let rename = Self("rename", "Rename", .chats, "r", [.command, .option])
    static let move = Self("move", "Move to Section", .chats, "s", [.command, .option])
    static let archive = Self("archive", "Archive", .chats, "a", [.command, .option])
    static let copyID = Self("copyID", "Copy Chat ID", .chats, "c", [.command, .option])

    static let coordinator = Self("coordinator", "Coordinator", .swarm, "0", [.command, .option])
    static let memberN = Self("memberN", "Member 1…9", .swarm, "1", [.command, .option], label: "⌥⌘1…9")
    static let nextMember = Self("nextMember", "Next Member", .swarm, .downArrow, [.command, .option])
    static let previousMember = Self("previousMember", "Previous Member", .swarm, .upArrow, [.command, .option])
    static let messageMember = Self("messageMember", "Message Member", .swarm, "2", [.command, .shift])
    static let newTab = Self("newTab", "New Web Page", .swarm, "t")
    static let closeTab = Self("closeTab", "Close Subpage", .swarm, "w")

    static let send = Self("send", "Send", .message, .return, [], label: "⏎")
    static let queue = Self("queue", "Queue", .message, .return)
    static let stop = Self("stop", "Stop", .message, ".")
    static let lastMessage = Self("lastMessage", "Last Message", .message, .upArrow, [], label: "↑")
    static let attach = Self("attach", "Add Photos or Files", .message, "u")


    /// In the order of the ⌘/ panel.
    static let all: [Shortcut] = [
        newChat, quickOpen, searchChats, chatList, members, details, messageBox, panel, settings,
        nextChat, previousChat, chatN, back, forward, pin, rename, move, archive, copyID,
        coordinator, memberN, nextMember, previousMember, messageMember, newTab, closeTab,
        send, queue, stop, lastMessage, attach,
    ]
}

/// A one-off request for whichever view should act on it; a new id makes the same request again.
struct Signal<Value: Hashable>: Equatable {
    var value: Value
    var id = UUID()
}

/// What the open conversation does when a shortcut reaches it.
enum ChatCommand: Hashable {
    case members, details, focus, attach, queue, stop, messageMember
}

/// The keyboard's share of a window's state.
@Observable @MainActor
final class Keys {
    var signal: Signal<ChatCommand>?
    var searchFocus = 0
    /// The sidebar column: shown (`.all`) or hidden (`.detailOnly`), remembered across launches.
    /// Never `.automatic`, which came back hidden whenever iPadOS resized the scene for a snapshot.
    var columns: NavigationSplitViewVisibility = UserDefaults.standard.bool(forKey: "sidebarHidden") ? .detailOnly : .all {
        didSet { UserDefaults.standard.set(columns == .detailOnly, forKey: "sidebarHidden") }
    }
    /// Whether the split sidebar column is currently mounted on screen (for accurate ⌘B in `.automatic`).
    var sidebarVisible = false
    var showPanel = false
    var showQuickOpen = false
    var renaming: String?
    var moving: String?
    /// An agent's Details sheet, Change Avatar picker and New Section prompt, opened from its menu
    /// (`AgentMenu`) wherever that was.
    var details: String?
    var picking: IconPickerTarget?
    var newSectionFor: String?
    /// The new-chat screen takes the focus when it next appears.
    var focusHome = false
    /// True when the user last interacted with (or currently focuses) the right-hand member pane.
    var paneFocused = false
    /// Member conversation remembered when `⌘[` leaves the right pane back to `.members`, for `⌘]`.
    var forwardPaneMember: String?
    @ObservationIgnored var undo: UndoManager?

    func send(_ command: ChatCommand) { signal = Signal(value: command) }
}

// MARK: Actions

extension Nav {
    /// The conversation on screen: the one picked from the list.
    var active: String? { current }

    /// True when a member chat is open in the right pane and currently owns focus or last interaction.
    var isPaneActive: Bool {
        guard paneMember != nil else { return false }
        if !split {
            return drawer == .swarm
        }
        guard showPane else { return false }
        if loadedPaneHost?.webView.containsFirstResponder == true { return true }
        if rootHost.webView.containsFirstResponder { return false }
        return keys.paneFocused
    }

    /// The conversation currently targeted by keyboard shortcuts (main column or active right member pane).
    var focusedSessionID: String? {
        isPaneActive ? paneMember : active
    }

    /// The chat list's order as `ThreadsView` draws it: pinned, then the sections, then the rest,
    /// each chat followed by its pinned workers. Folded sections are skipped, and the archive is left out.
    func order(_ model: AppModel, skipFolded: Bool = true) -> [String] {
        let folded = skipFolded
            ? Set((UserDefaults.standard.string(forKey: "sidebarFolds") ?? "").split(separator: "\n").map(String.init))
            : []
        let pinned = model.sessions.filter(\.isPinned)
        let rest = model.sessions.filter { !$0.isPinned }
        let sectioned = model.sections.filter { !folded.contains("section:" + $0) }
            .flatMap { s in rest.filter { $0.section == s } }
        let loose = rest.filter { $0.section == nil || !model.sections.contains($0.section ?? "") }
        let chats = (folded.contains("pinned") ? [] : pinned) + sectioned + (folded.contains("recent") ? [] : loose)
        return chats.flatMap { s in [s.id] + (model.pinnedWorkers[s.id] ?? []).map(\.id) }
    }

    /// Opens an entry of `order`: a pinned worker goes to the main column, as a click on its row does.
    private func openEntry(_ id: String, _ model: AppModel) {
        if model.pinnedWorkers.values.contains(where: { $0.contains { $0.id == id } }) {
            openInMain(id)
        } else {
            open(id)
        }
    }

    func stepChat(_ by: Int, _ model: AppModel) {
        let ids = order(model)
        guard !ids.isEmpty else { return }
        guard let current, let i = ids.firstIndex(of: current) else {
            return openEntry(by > 0 ? ids[0] : ids[ids.count - 1], model)
        }
        openEntry(ids[(i + by + ids.count) % ids.count], model)
    }

    func chat(_ n: Int, _ model: AppModel) {
        let ids = order(model)
        if n < ids.count { openEntry(ids[n], model) }
    }

    func newChat() {
        startNewChat()
        close()
    }

    /// Shows the new-chat screen with the cursor in its composer (the sidebar's New Chat button and ⌘N).
    func startNewChat() {
        if current == nil, page == nil {
            slideClosed()
            keys.send(.focus)
        } else {
            keys.focusHome = true
            home()
        }
    }

    func goBack() {
        guard pane != .members else { return }
        keys.forwardPaneMember = paneMember
        pane = .members
    }

    func goForward() {
        if paneMember == nil, let id = keys.forwardPaneMember {
            keys.forwardPaneMember = nil
            showMember(id)
        }
    }

    /// The coordinator and then each member that has a conversation, in the swarm's own order.
    func crew(_ model: AppModel) -> [String] {
        guard let id = active, let swarm = model.swarm(for: id) else { return [] }
        return [swarm.id] + swarm.members.compactMap(\.conversation)
    }

    /// The coordinator opens as the main chat wherever it is tapped (Overview, Board, a chat link,
    /// a shortcut). Workers, pinned or not, open as a page in the pane or the right drawer: a pin
    /// only gives a worker a row in the chat list.
    func opensInMain(_ conversation: String) -> Bool {
        guard let model = appModel, let swarmID = model.swarm(for: conversation)?.id else { return false }
        return conversation == swarmID
    }

    func openMember(_ conversation: String) {
        if conversation != current, opensInMain(conversation) {
            openInMain(conversation)
            return
        }
        if split {
            showMember(conversation)
        } else {
            if conversation == current {
                slideClosed()
                return
            }
            phoneOpen(.member(conversation))
        }
    }

    func member(_ n: Int, _ model: AppModel) {
        let crew = crew(model)
        if n < crew.count { openMember(crew[n]) }
    }

    func stepMember(_ by: Int, _ model: AppModel) {
        let crew = crew(model)
        guard !crew.isEmpty else { return }
        let i = (paneMember ?? active).flatMap { crew.firstIndex(of: $0) } ?? 0
        openMember(crew[(i + by + crew.count) % crew.count])
    }

    func organize(_ id: String, _ change: [String: Any], undo: [String: Any], name: String, _ model: AppModel) {
        let manager = keys.undo
        Task { await model.organize(id, change) }
        manager?.registerUndo(withTarget: self) { nav in
            Task { @MainActor in nav.organize(id, undo, undo: change, name: name, model) }
        }
        manager?.setActionName(name)
    }

    func pin(_ model: AppModel) {
        guard let id = current, let s = model.summary(id) else { return }
        organize(id, ["pinned": AppModel.pinValue(!s.isPinned)],
                 undo: ["pinned": AppModel.pinValue(s.isPinned, at: s.pinnedAt)], name: s.isPinned ? "Unpin" : "Pin", model)
    }

    func archive(_ model: AppModel) {
        guard let id = current else { return }
        let ids = order(model)
        let next = ids.firstIndex(of: id).flatMap { i in i + 1 < ids.count ? ids[i + 1] : (i > 0 ? ids[i - 1] : nil) }
        organize(id, ["archived": true], undo: ["archived": false], name: "Archive", model)
        if let next { open(next) } else { home() }
    }

    func move(_ id: String, to section: String?, _ model: AppModel) {
        let old = model.summary(id)?.section
        organize(id, ["section": section ?? NSNull()], undo: ["section": old ?? NSNull()], name: "Move", model)
    }
}

// MARK: Menu bar

struct SwarmCommands: Commands {
    let model: AppModel
    @FocusedValue(Nav.self) private var nav

    var body: some Commands {
        // Plain text only: the Format menu would take ⌘B, ⌘I and ⌘U.
        CommandGroup(replacing: .textFormatting) {}
        CommandGroup(replacing: .newItem) {
            item(.newChat) { $0.newChat() }
            item(.quickOpen) { $0.keys.showQuickOpen.toggle() }
            Divider()
            item(.attach) { $0.keys.send(.attach) }
        }
        CommandGroup(replacing: .sidebar) {
            item(.chatList) { nav in
                if nav.hasDrawer {
                    nav.toggle()
                } else {
                    let hide = nav.keys.columns == .all
                        || (nav.keys.columns == .automatic && nav.keys.sidebarVisible)
                    withAnimation { nav.keys.columns = hide ? .detailOnly : .all }
                }
            }
            item(.searchChats) { nav in
                if nav.hasDrawer, !nav.showThreads { nav.toggle() }
                if nav.keys.columns == .detailOnly { nav.keys.columns = .all }
                nav.keys.searchFocus += 1
            }
            item(.members, needs: chat) { $0.keys.send(.members) }
            item(.details, needs: chat) { $0.keys.send(.details) }
        }
        CommandMenu("Chat") {
            item(.back, needs: { ($0.split ? $0.showPane : $0.drawer == .swarm) && $0.pane != .members }) { $0.goBack() }
            item(.forward, needs: { $0.paneMember == nil && $0.keys.forwardPaneMember != nil }) { $0.goForward() }
            item(.nextChat) { $0.stepChat(1, model) }
            item(.previousChat) { $0.stepChat(-1, model) }
            Menu("Go to Chat") {
                ForEach(1..<10) { n in
                    Button("Chat \(n)") { nav?.chat(n - 1, model) }
                        .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: .command)
                }
            }
            .disabled(nav == nil)
            Divider()
            item(.pin, needs: picked) { $0.pin(model) }
            item(.rename, needs: picked) { $0.keys.renaming = $0.current }
            item(.move, needs: picked) { $0.keys.moving = $0.current }
            item(.archive, needs: picked) { $0.archive(model) }
            item(.copyID, needs: chat) { UIPasteboard.general.string = $0.focusedSessionID }
        }
        // Named "Agents": on Mac Catalyst a CommandMenu sharing the app's name collides with the
        // application menu and drops both this menu and Settings… (⌘,).
        CommandMenu("Agents") {
            item(.coordinator, needs: swarm) { $0.member(0, model) }
            Menu("Go to Member") {
                ForEach(1..<10) { n in
                    Button("Member \(n)") { nav?.member(n, model) }
                        .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: [.command, .option])
                }
            }
            .disabled(nav.map { !swarm($0) } ?? true)
            item(.nextMember, needs: swarm) { $0.stepMember(1, model) }
            item(.previousMember, needs: swarm) { $0.stepMember(-1, model) }
            Divider()
            item(.messageMember, needs: swarm) { $0.keys.send(.messageMember) }
            Divider()
            item(.newTab, needs: paneChat) { nav in nav.openWeb(nil, in: scopeID(nav)) }
            item(.closeTab, needs: { nav in paneChat(nav) && nav.showPane && nav.pane != .members }) { nav in
                if case .web(let id) = nav.pane, let scope = scopeID(nav) {
                    nav.closeTab(.web(id), in: scope)
                } else if nav.pane.isAgent {
                    nav.pane = .members
                } else {
                    nav.closeContent()
                }
            }
            item(.queue) { $0.keys.send(.queue) }
            item(.messageBox) { $0.keys.send(.focus) }
            item(.stop, needs: chat) { $0.keys.send(.stop) }
        }
        CommandGroup(replacing: .help) {
            item(.panel) { $0.keys.showPanel.toggle() }
        }
    }

    private func chat(_ nav: Nav) -> Bool { nav.active != nil }
    private func picked(_ nav: Nav) -> Bool { nav.current != nil }
    private func swarm(_ nav: Nav) -> Bool { nav.active.flatMap { model.swarm(for: $0) } != nil }
    private func scopeID(_ nav: Nav) -> String? { nav.active }
    /// The right pane is available: iPad or Mac with an active conversation.
    private func paneChat(_ nav: Nav) -> Bool { nav.split && nav.active != nil }

    private func item(_ s: Shortcut, needs: (Nav) -> Bool = { _ in true }, _ run: @escaping (Nav) -> Void) -> some View {
        Button(s.title) { if let nav { run(nav) } }
            .keyboardShortcut(s.key, modifiers: s.modifiers)
            .disabled(nav.map { !needs($0) } ?? true)
    }
}

// MARK: Window-level pieces

/// Hooks a window up to the menu bar, and hosts what the shortcuts open over the whole window.
struct KeyboardHost: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    @Environment(\.undoManager) private var undo
    @State private var name = ""

    func body(content: Content) -> some View {
        @Bindable var keys = nav.keys
        content
            .focusedSceneValue(nav)
#if targetEnvironment(macCatalyst)
            .sheet(item: Binding(get: { nav.step }, set: { nav.step = $0 })) { step in
                StepSheet(step: step).environment(model)
            }
#endif
            .onChange(of: undo, initial: true) { _, u in keys.undo = u }
            .onChange(of: nav.current) { _, _ in
                keys.forwardPaneMember = nil
                keys.paneFocused = false
            }
            .onChange(of: nav.showPane) { _, shown in
                if !shown { keys.paneFocused = false }
            }
            .onChange(of: nav.pane) { _, pane in
                if case .member = pane {
                    keys.forwardPaneMember = nil
                } else {
                    keys.paneFocused = false
                }
            }
            .sheet(isPresented: $keys.showPanel) {
                ShortcutsPanel().environment(model).environment(nav)
            }
            .sheet(isPresented: $keys.showQuickOpen) {
                QuickOpen().environment(model).environment(nav)
            }
            .sheet(item: Binding(get: { keys.details.map(InfoTarget.init) }, set: { keys.details = $0?.id })) { target in
                InfoView(sessionID: target.id).environment(model).environment(nav).sheetSize()
            }
            .iconPicker($keys.picking)
            .textPrompt("Rename", isPresented: Binding(get: { keys.renaming != nil }, set: { if !$0 { keys.renaming = nil } }),
                        text: $name, placeholder: "Name") {
                let title = name.trimmingCharacters(in: .whitespaces)
                if let id = keys.renaming { Task { await model.organize(id, ["title": title]) } }
            }
            .onChange(of: keys.renaming) { _, id in
                if let id { name = AgentFacts(id: id, model: model).name }
            }
            .textPrompt("New Section", isPresented: Binding(get: { keys.newSectionFor != nil }, set: { if !$0 { keys.newSectionFor = nil } }),
                        text: $name, placeholder: "Name") {
                let section = name.trimmingCharacters(in: .whitespaces)
                if let id = keys.newSectionFor, !section.isEmpty { nav.move(id, to: section, model) }
            }
            .onChange(of: keys.newSectionFor) { _, id in
                if id != nil { name = "" }
            }
            .confirmationDialog("Move to Section", isPresented: Binding(get: { keys.moving != nil }, set: { if !$0 { keys.moving = nil } })) {
                if let id = keys.moving {
                    ForEach(model.sections, id: \.self) { section in
                        Button(section) { nav.move(id, to: section, model) }
                    }
                    if model.summary(id)?.section != nil {
                        Button("Remove from Section") { nav.move(id, to: nil, model) }
                    }
                }
            }
    }
}

/// ⌘/: every shortcut, searchable.
struct ShortcutsPanel: View {
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let q = query.trimmingCharacters(in: .whitespaces)
        let rows = Shortcut.all.filter { q.isEmpty || $0.title.localizedCaseInsensitiveContains(q) }
        NavigationStack {
            List {
                ForEach(Shortcut.Group.allCases, id: \.self) { group in
                    let mine = rows.filter { $0.group == group }
                    if !mine.isEmpty {
                        Section(group.rawValue) {
                            ForEach(mine) { s in
                                LabeledContent(s.title) {
                                    Text(s.glyphs).font(.ui(size: 15).monospacedDigit()).foregroundStyle(.primary)
                                }
                            }
                        }
                    }
                }
            }
            .overlay {
                if rows.isEmpty { ContentUnavailableView.search(text: q) }
            }
            .searchable(text: $query)
            .navigationTitle("Keyboard Shortcuts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
#if targetEnvironment(macCatalyst)
        .frame(minWidth: 420, idealWidth: 480, minHeight: 520, idealHeight: 640)
#else
        .frame(idealWidth: 480, idealHeight: 600)
        .presentationSizing(.fitted)
#endif
    }
}

/// ⌘K: jump to a chat, or to a member of the swarm on screen.
struct QuickOpen: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var picked = 0
    @FocusState private var focused: Bool

    private struct Hit: Identifiable {
        let id: String
        let title: String
        let detail: String?
        let member: Bool
        let look: Look
        let state: AgentState?
    }

    private var hits: [Hit] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let onlyMembers = q.hasPrefix("@")
        let term = onlyMembers ? String(q.dropFirst()) : q
        let match = { (s: String) in term.isEmpty || s.localizedCaseInsensitiveContains(term) }
        var out: [Hit] = []
        if let id = nav.active, let swarm = model.swarm(for: id) {
            let memberLooks = Looks.members(swarm.members)
            for m in swarm.members where m.conversation != nil && (match(m.name) || match(m.label)) {
                let look = memberLooks[m.name] ?? Looks.member(m)
                out.append(Hit(id: m.conversation!, title: m.label, detail: m.activity, member: true,
                               look: look, state: model.agentState(m)))
            }
        }
        if !onlyMembers {
            let byID = Dictionary(model.sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for id in nav.order(model, skipFolded: false) {
                guard let s = byID[id], match(s.title) || match(s.preview) else { continue }
                out.append(Hit(id: s.id, title: plain(s.title), detail: s.folderName, member: false,
                               look: Looks.session(s), state: model.agentState(s.id)))
            }
        }
        return Array(out.prefix(40))
    }

    var body: some View {
        let hits = hits
        VStack(spacing: 0) {
            TextField("Chats and @members", text: $query)
                .font(.ui(size: 18))
                .textFieldStyle(.plain)
                .padding(16)
                .focused($focused)
                .onSubmit { go(hits) }
                .onKeyPress(.downArrow) { picked = min(picked + 1, max(hits.count - 1, 0)); return .handled }
                .onKeyPress(.upArrow) { picked = max(picked - 1, 0); return .handled }
                .onKeyPress(.escape) { dismiss(); return .handled }
            Divider()
            ScrollViewReader { proxy in
                List(Array(hits.enumerated()), id: \.element.id) { i, hit in
                    Button { picked = i; go(hits) } label: {
                        HStack(spacing: 10) {
                            AgentIcon(look: hit.look, size: 18, state: hit.state)
                            Text(hit.title).font(.ui(size: 15)).lineLimit(1)
                            Spacer(minLength: 8)
                            if let d = hit.detail { Text(plain(d)).font(.ui(size: 13)).foregroundStyle(Color.ink2).lineLimit(1) }
                        }
                        .hitArea(.rect)
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(i == picked ? Color.accentColor.opacity(0.18) : Color.clear)
                    .id(hit.id)
                }
                .listStyle(.plain)
                .overlay {
                    if hits.isEmpty { ContentUnavailableView.search(text: query) }
                }
                .onChange(of: picked) { _, p in if p < hits.count { proxy.scrollTo(hits[p].id) } }
            }
        }
        .onKeyPress(.downArrow) { picked = min(picked + 1, max(hits.count - 1, 0)); return .handled }
        .onKeyPress(.upArrow) { picked = max(picked - 1, 0); return .handled }
        .background {
            // Esc closes it wherever the focus is.
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).hidden()
        }
        .onChange(of: query) { _, _ in picked = 0 }
        .onAppear { focused = true }
#if targetEnvironment(macCatalyst)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 420, idealHeight: 460)
#else
        .frame(idealWidth: 540, idealHeight: 440)
        .presentationSizing(.fitted)
#endif
    }

    private func go(_ hits: [Hit]) {
        guard picked < hits.count else { return }
        let hit = hits[picked]
        if hit.member {
            nav.openMember(hit.id)
        } else {
            nav.open(hit.id)
            nav.close()
        }
        dismiss()
    }
}
