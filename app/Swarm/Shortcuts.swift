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
    static let newSwarm = Self("newSwarm", "New Swarm", .general, "n", [.command, .shift])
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

    static let send = Self("send", "Send", .message, .return, [], label: "⏎")
    static let queue = Self("queue", "Queue", .message, .return)
    static let stop = Self("stop", "Stop", .message, ".")
    static let lastMessage = Self("lastMessage", "Last Message", .message, .upArrow, [], label: "↑")
    static let attach = Self("attach", "Add Photos or Files", .message, "u")

    static let toggleSteps = Self("toggleSteps", "Toggle Latest Steps", .conversation, "e", [.command, .shift])
    static let expandAll = Self("expandAll", "Expand All Steps", .conversation, .rightArrow, [.command, .option])
    static let collapseAll = Self("collapseAll", "Collapse All Steps", .conversation, .leftArrow, [.command, .option])

    /// In the order of the ⌘/ panel.
    static let all: [Shortcut] = [
        newChat, newSwarm, quickOpen, searchChats, chatList, members, details, messageBox, panel, settings,
        nextChat, previousChat, chatN, back, forward, pin, rename, move, archive, copyID,
        coordinator, memberN, nextMember, previousMember, messageMember,
        send, queue, stop, lastMessage, attach,
        toggleSteps, expandAll, collapseAll,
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

enum FoldCommand: Hashable {
    case toggleLatest, expandAll, collapseAll
}

/// The keyboard's share of a window's state.
@Observable @MainActor
final class Keys {
    var signal: Signal<ChatCommand>?
    var fold: Signal<FoldCommand>?
    var searchFocus = 0
    var columns: NavigationSplitViewVisibility = .automatic
    var showPanel = false
    var showQuickOpen = false
    var renaming: String?
    var moving: String?
    /// The new-chat screen takes the focus when it next appears.
    var focusHome = false
    @ObservationIgnored var undo: UndoManager?

    func send(_ command: ChatCommand) { signal = Signal(value: command) }
    func fold(_ command: FoldCommand) { fold = Signal(value: command) }
}

// MARK: Actions

extension Nav {
    /// The conversation on screen: the top of the stack, or the one picked from the list.
    var active: String? {
        if case .session(let id)? = path.last { return id }
        return current
    }

    /// The chat list's order: pinned, then the sections, then the rest (as `ThreadsView` draws it).
    func order(_ model: AppModel) -> [String] {
        let pinned = model.sessions.filter(\.isPinned)
        let rest = model.sessions.filter { !$0.isPinned }
        let sectioned = model.sections.flatMap { s in rest.filter { $0.section == s } }
        let loose = rest.filter { $0.section == nil || !model.sections.contains($0.section ?? "") }
        return (pinned + sectioned + loose).map(\.id)
    }

    func stepChat(_ by: Int, _ model: AppModel) {
        let ids = order(model)
        guard !ids.isEmpty else { return }
        guard let current, let i = ids.firstIndex(of: current) else { return open(by > 0 ? ids[0] : ids[ids.count - 1]) }
        open(ids[(i + by + ids.count) % ids.count])
    }

    func chat(_ n: Int, _ model: AppModel) {
        let ids = order(model)
        if n < ids.count { open(ids[n]) }
    }

    func newChat(_ model: AppModel, swarm: Bool) {
        model.newSwarm = swarm
        if current == nil, path.isEmpty {
            keys.send(.focus)
        } else {
            keys.focusHome = true
            home()
        }
        close()
    }

    func goBack() {
        if path.isEmpty, paneMember != nil {
            withAnimation(.snappy(duration: 0.25)) { pane = .members }
            return
        }
        guard let last = path.last else { return }
        keepForward = true
        path.removeLast()
        forward.append(last)
    }

    func goForward() {
        guard let next = forward.popLast() else { return }
        keepForward = true
        path.append(next)
    }

    /// The coordinator and then each member that has a conversation, in the swarm's own order.
    func crew(_ model: AppModel) -> [String] {
        guard let id = active, let swarm = model.swarm(for: id) else { return [] }
        return [swarm.id] + swarm.members.compactMap(\.conversation)
    }

    func openMember(_ conversation: String) {
        if split {
            path = []
            showMember(conversation)
        } else {
            path = conversation == current ? [] : [.session(conversation)]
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
        organize(id, ["pinned": !s.isPinned], undo: ["pinned": s.isPinned], name: s.isPinned ? "Unpin" : "Pin", model)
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
            item(.newChat) { $0.newChat(model, swarm: false) }
            item(.newSwarm) { $0.newChat(model, swarm: true) }
            item(.quickOpen) { $0.keys.showQuickOpen = true }
            Divider()
            item(.attach) { $0.keys.send(.attach) }
        }
        CommandGroup(replacing: .sidebar) {
            item(.chatList) { nav in
                if nav.hasDrawer {
                    nav.toggle()
                } else {
                    withAnimation { nav.keys.columns = nav.keys.columns == .detailOnly ? .all : .detailOnly }
                }
            }
            item(.searchChats) { nav in
                if nav.hasDrawer, !nav.showThreads { nav.toggle() }
                if nav.keys.columns == .detailOnly { nav.keys.columns = .all }
                nav.keys.searchFocus += 1
            }
            item(.members, needs: swarm) { $0.keys.send(.members) }
            item(.details, needs: chat) { $0.keys.send(.details) }
            Divider()
            item(.toggleSteps, needs: chat) { $0.keys.fold(.toggleLatest) }
            item(.expandAll, needs: chat) { $0.keys.fold(.expandAll) }
            item(.collapseAll, needs: chat) { $0.keys.fold(.collapseAll) }
        }
        CommandMenu("Chat") {
            item(.back, needs: { !$0.path.isEmpty || $0.paneMember != nil }) { $0.goBack() }
            item(.forward, needs: { !$0.forward.isEmpty }) { $0.goForward() }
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
            item(.copyID, needs: chat) { UIPasteboard.general.string = $0.active }
        }
        CommandMenu("Swarm") {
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
            item(.queue) { $0.keys.send(.queue) }
            item(.messageBox) { $0.keys.send(.focus) }
            item(.stop, needs: chat) { $0.keys.send(.stop) }
        }
        CommandGroup(replacing: .help) {
            item(.panel) { $0.keys.showPanel = true }
        }
    }

    private func chat(_ nav: Nav) -> Bool { nav.active != nil }
    private func picked(_ nav: Nav) -> Bool { nav.current != nil }
    private func swarm(_ nav: Nav) -> Bool { nav.active.flatMap { model.swarm(for: $0) } != nil }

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
            .overlay {
                if let step = nav.step {
                    StepModal(step: step) { withAnimation(.easeOut(duration: 0.15)) { nav.step = nil } }
                        .environment(model)
                        .transition(.opacity)
                }
            }
#endif
            .onChange(of: undo, initial: true) { _, u in keys.undo = u }
            .sheet(isPresented: $keys.showPanel) {
                ShortcutsPanel().environment(model).environment(nav)
            }
            .sheet(isPresented: $keys.showQuickOpen) {
                QuickOpen().environment(model).environment(nav)
            }
            .alert("Rename", isPresented: Binding(get: { keys.renaming != nil }, set: { if !$0 { keys.renaming = nil } })) {
                TextField("Title", text: $name)
                Button("Cancel", role: .cancel) {}
                Button("OK") {
                    if let id = keys.renaming { Task { await model.organize(id, ["title": name]) } }
                }
            }
            .onChange(of: keys.renaming) { _, id in
                if let id { name = model.summary(id)?.title ?? "" }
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
        .frame(minWidth: 420, idealWidth: 480, minHeight: 520, idealHeight: 640)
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
    }

    private var hits: [Hit] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let onlyMembers = q.hasPrefix("@")
        let term = onlyMembers ? String(q.dropFirst()) : q
        let match = { (s: String) in term.isEmpty || s.localizedCaseInsensitiveContains(term) }
        var out: [Hit] = []
        if let id = nav.active, let swarm = model.swarm(for: id) {
            for m in swarm.members where m.conversation != nil && match(m.name) {
                out.append(Hit(id: m.conversation!, title: m.name, detail: m.activity, member: true))
            }
        }
        if !onlyMembers {
            let byID = Dictionary(model.sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for id in nav.order(model) {
                guard let s = byID[id], match(s.title) || match(s.preview) else { continue }
                out.append(Hit(id: s.id, title: plain(s.title), detail: s.folderName, member: false))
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
                            Sym(hit.member ? "hive" : "chat_bubble", size: 18).foregroundStyle(Color.ink2)
                            Text(hit.title).font(.ui(size: 15)).lineLimit(1)
                            Spacer(minLength: 8)
                            if let d = hit.detail { Text(plain(d)).font(.ui(size: 13)).foregroundStyle(Color.ink2).lineLimit(1) }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(i == picked ? Color.accentColor.opacity(0.18) : Color.clear)
                    .id(hit.id)
                }
                .listStyle(.plain)
                .onChange(of: picked) { _, p in if p < hits.count { proxy.scrollTo(hits[p].id) } }
            }
        }
        .background {
            // Esc closes it wherever the focus is.
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).hidden()
        }
        .onChange(of: query) { _, _ in picked = 0 }
        .onAppear { focused = true }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 420, idealHeight: 460)
    }

    private func go(_ hits: [Hit]) {
        guard picked < hits.count else { return }
        let hit = hits[picked]
        if hit.member { nav.openMember(hit.id) } else { nav.open(hit.id) }
        nav.close()
        dismiss()
    }
}
