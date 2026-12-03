import GameController
import SwiftUI
import UIKit

// Commands: one table of everything the app can do. It feeds the command center (⌘K, ⌘⇧P), the
// Mac and iPad menu bar and the iPad's ⌘ overlay, the way VS Code's commands carry its keybindings.
// A command acts on the window's `Nav`, and on an agent: the one the command center points at, or
// the conversation the keyboard is in.

/// What a command runs against.
@MainActor
struct CommandContext {
    let nav: Nav
    let model: AppModel
    let openWindow: OpenWindowAction?
    /// The agent the command acts on.
    let target: String?

    var agent: AgentFacts? { target.map { AgentFacts(id: $0, model: model) } }
    /// The target's swarm (it is the coordinator or one of the members).
    var swarm: SwarmDetail? { target.flatMap { model.swarm(for: $0) ?? model.member(for: $0)?.swarm } }
    /// The right pane can show pages: iPad or Mac, with a conversation open.
    var paneChat: Bool { nav.split && nav.active != nil }
}

/// One row of a command's own list (a model, a section, a machine).
struct Choice: Identifiable {
    let id: String
    let title: String
    var detail: String?
    var symbol: String?
    var look: Look?
    var state: AgentState?
    var checked = false
    let run: @MainActor () -> CommandStep?
}

/// What the command center shows after a command ran, when the command needs more from him.
enum CommandStep {
    /// Pick one row.
    case pick(String, [Choice])
    /// Type a value: title, placeholder, the starting text, and what to do with it.
    case input(String, String, String, @MainActor (String) -> Void)
}

struct AppCommand: Identifiable {
    enum Group: String, CaseIterable {
        case general = "General", chats = "Chats", swarm = "Swarm", message = "Message", conversation = "Conversation"
    }

    let id: String
    let title: String
    /// Chinese names, so pinyin finds the command too.
    let zh: [String]
    let symbol: String
    let group: Group
    var key: KeyEquivalent?
    var modifiers: EventModifiers = .command
    /// Shown in place of the keys, for a range (⌘1…9).
    var label: String?
    /// False for commands that only make sense as keys (⌘1…9, the command center itself).
    var listed = true
    /// The title for this target ("Unpin" for a pinned agent).
    var name: (@MainActor (CommandContext) -> String)?
    var needs: @MainActor (CommandContext) -> Bool = { _ in true }
    let run: @MainActor (CommandContext) -> CommandStep?

    @MainActor func title(_ ctx: CommandContext) -> String { name?(ctx) ?? title }

    var glyphs: String? {
        if let label { return label }
        guard let key else { return nil }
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
}

@MainActor
enum Cmd {
    private static func make(_ id: String, _ title: String, _ zh: [String], _ symbol: String, _ group: AppCommand.Group,
                             _ key: KeyEquivalent? = nil, _ modifiers: EventModifiers = .command, label: String? = nil,
                             listed: Bool = true, name: (@MainActor (CommandContext) -> String)? = nil,
                             needs: @escaping @MainActor (CommandContext) -> Bool = { _ in true },
                             run: @escaping @MainActor (CommandContext) -> CommandStep?) -> AppCommand {
        AppCommand(id: id, title: title, zh: zh, symbol: symbol, group: group, key: key, modifiers: modifiers,
                   label: label, listed: listed, name: name, needs: needs, run: run)
    }

    private static let chat: @MainActor (CommandContext) -> Bool = { $0.nav.active != nil }
    private static let agent: @MainActor (CommandContext) -> Bool = { $0.target != nil }
    private static let inSwarm: @MainActor (CommandContext) -> Bool = { ctx in ctx.nav.active.flatMap { ctx.model.swarm(for: $0) } != nil }

    // MARK: General

    static let commandCenter = make("commandCenter", "Command Center", ["命令中心"], "command", .general, "k", listed: false) {
        $0.nav.keys.openPalette()
        return nil
    }
    static let showCommands = make("showCommands", "Show All Commands", ["所有命令"], "command", .general, "p", [.command, .shift], listed: false) {
        $0.nav.keys.openPalette(">")
        return nil
    }
    static let newChat = make("newChat", "New Chat", ["新对话", "新建"], "square.and.pencil", .general, "n") {
        $0.nav.newChat()
        return nil
    }
    static let instructions = make("instructions", "Open Instructions", ["指令", "规则"], Page.instructions.symbol, .general) {
        $0.nav.openPage(.instructions)
        return nil
    }
    static let plugins = make("plugins", "Open Plugins", ["插件"], Page.plugins.symbol, .general) {
        $0.nav.openPage(.plugins)
        return nil
    }
    static let settings = make("settings", "Settings", ["设置"], "gearshape", .general, ",") { ctx in
        if let open = ctx.openWindow { ctx.model.openSettings(open) } else { ctx.model.showSettings = true }
        return nil
    }
    static let appearance = make("appearance", "Change Appearance", ["外观", "深色模式", "浅色模式"], "circle.lefthalf.filled", .general) { _ in
        let now = UserDefaults.standard.string(forKey: Prefs.appearance) ?? "system"
        let rows = [("system", "System"), ("light", "Light"), ("dark", "Dark")].map { value, title in
            Choice(id: value, title: title, checked: value == now) {
                UserDefaults.standard.set(value, forKey: Prefs.appearance)
                return nil
            }
        }
        return .pick("Appearance", rows)
    }
    static let chatList = make("chatList", "Toggle Chat List", ["侧边栏", "对话列表"], "sidebar.left", .general, "b") { ctx in
        let nav = ctx.nav
        if nav.hasDrawer {
            nav.toggle()
        } else {
            let hide = nav.keys.columns == .all || (nav.keys.columns == .automatic && nav.keys.sidebarVisible)
            withAnimation { nav.keys.columns = hide ? .detailOnly : .all }
        }
        return nil
    }
    static let searchChats = make("searchChats", "Search Chats", ["搜索对话"], "magnifyingglass", .general, "f", [.command, .option]) { ctx in
        let nav = ctx.nav
        if nav.hasDrawer, !nav.showThreads { nav.toggle() }
        if nav.keys.columns == .detailOnly { nav.keys.columns = .all }
        nav.keys.searchFocus += 1
        return nil
    }
    static let members = make("members", "Toggle Members", ["成员", "右栏"], "person.2", .general, "i", [.command, .option], needs: chat) {
        $0.nav.keys.send(.members)
        return nil
    }
    static let details = make("details", "Details", ["详情", "信息"], "info.circle", .general, "i", needs: agent) {
        $0.nav.keys.details = $0.target
        return nil
    }
    static let reportBug = make("reportBug", "Report a Bug", ["报 bug", "反馈", "问题", "截图"], "ladybug", .general, "b", [.command, .shift]) {
        BugReport.begin(model: $0.model, nav: $0.nav)
        return nil
    }
    static let messageBox = make("messageBox", "Focus Message Box", ["输入框"], "text.cursor", .general, "l") {
        $0.nav.keys.send(.focus)
        return nil
    }

    // MARK: Chats

    static let nextChat = make("nextChat", "Next Chat", ["下一个对话"], "chevron.down", .chats, "]", [.command, .shift]) {
        $0.nav.stepChat(1, $0.model)
        return nil
    }
    static let previousChat = make("previousChat", "Previous Chat", ["上一个对话"], "chevron.up", .chats, "[", [.command, .shift]) {
        $0.nav.stepChat(-1, $0.model)
        return nil
    }
    static let chatN = make("chatN", "Chat 1…9", [], "number", .chats, "1", label: "⌘1…9", listed: false) { _ in nil }
    static let back = make("back", "Back", ["后退", "返回"], "chevron.left", .chats, "[",
                           needs: { ctx in let n = ctx.nav; return (n.split ? n.showPane : n.drawer == .swarm) && n.pane != .members }) {
        $0.nav.goBack()
        return nil
    }
    static let forward = make("forward", "Forward", ["前进"], "chevron.right", .chats, "]",
                              needs: { ctx in ctx.nav.paneMember == nil && ctx.nav.keys.forwardPaneMember != nil }) {
        $0.nav.goForward()
        return nil
    }
    static let pin = make("pin", "Pin", ["置顶", "取消置顶"], "pin", .chats, "p", [.command, .option],
                          name: { $0.agent?.pinned == true ? "Unpin" : "Pin" },
                          needs: { $0.agent.map { !$0.archived && !$0.archiving } ?? false }) { ctx in
        guard let id = ctx.target, let agent = ctx.agent, !agent.archived, !agent.archiving else { return nil }
        if !agent.isWorker, let s = agent.summary {
            ctx.nav.organize(id, ["pinned": AppModel.pinValue(!s.isPinned)],
                             undo: ["pinned": AppModel.pinValue(s.isPinned, at: s.pinnedAt)], name: s.isPinned ? "Unpin" : "Pin", ctx.model)
        } else {
            agent.togglePin(ctx.model)
        }
        return nil
    }
    static let rename = make("rename", "Rename", ["重命名", "改名"], "pencil", .chats, "r", [.command, .option], needs: agent) { ctx in
        guard let id = ctx.target, let agent = ctx.agent else { return nil }
        let model = ctx.model
        return .input("Rename", "Name", agent.name) { text in
            let title = text.trimmingCharacters(in: .whitespaces)
            if !title.isEmpty { Task { await model.organize(id, ["title": title]) } }
        }
    }
    static let move = make("move", "Move to Section", ["移动到分区", "分组"], "folder", .chats, "s", [.command, .option],
                           needs: { $0.agent.map { !$0.isWorker && !$0.archived } ?? false }) { ctx in
        guard let id = ctx.target else { return nil }
        let nav = ctx.nav, model = ctx.model
        let current = model.summary(id)?.section
        var rows = model.sections.map { section in
            Choice(id: "s:" + section, title: section, symbol: "folder", checked: section == current) {
                nav.move(id, to: section, model)
                return nil
            }
        }
        rows.append(Choice(id: "new", title: "New Section", symbol: "folder.badge.plus") {
            .input("New Section", "Name", "") { text in
                let section = text.trimmingCharacters(in: .whitespaces)
                if !section.isEmpty { nav.move(id, to: section, model) }
            }
        })
        if current != nil {
            rows.append(Choice(id: "remove", title: "Remove from Section", symbol: "folder.badge.minus") {
                nav.move(id, to: nil, model)
                return nil
            })
        }
        return .pick("Move to Section", rows)
    }
    static let archive = make("archive", "Archive", ["归档", "取消归档"], "archivebox", .chats, "a", [.command, .option],
                              name: { $0.agent?.archived == true ? "Unarchive" : ($0.agent?.archiving == true ? "Cancel Archive" : "Archive") }, needs: agent) { ctx in
        guard let id = ctx.target, let agent = ctx.agent else { return nil }
        if id == ctx.nav.current, !agent.isWorker, !agent.archived, !agent.archiving, !ctx.model.isInTurn(id) {
            ctx.nav.archive(ctx.model)
        } else {
            agent.toggleArchive(ctx.model, ctx.nav)
        }
        return nil
    }
    static let avatar = make("avatar", "Change Avatar", ["更换头像", "图标", "颜色"], "paintpalette", .chats, needs: agent) {
        $0.nav.keys.picking = $0.agent?.pickerTarget
        return nil
    }
    static let changeModel = make("changeModel", "Change Model", ["切换模型", "换模型"], "cpu", .chats,
                                  needs: { !$0.models.isEmpty }) { ctx in
        guard let id = ctx.target else { return nil }
        let model = ctx.model
        let models = ctx.models
        let current = ctx.currentModel(in: models)
        let rows = models.map { m in
            Choice(id: m.id, title: m.label, checked: m.id == current) {
                Task { await model.setModel(id, model: m.id) }
                return nil
            }
        }
        return .pick("Model", rows)
    }
    static let stop = make("stop", "Stop", ["停止", "中断"], "stop.circle", .chats, ".", needs: agent) { ctx in
        guard let id = ctx.target else { return nil }
        Task { await ctx.model.cancel(id) }
        return nil
    }
    static let copyID = make("copyID", "Copy ID", ["复制 ID"], "doc.on.doc", .chats, "c", [.command, .option],
                             needs: { $0.agent?.boardID($0.model) != nil }) {
        UIPasteboard.general.string = $0.agent?.boardID($0.model)
        return nil
    }

    // MARK: Swarm

    static let coordinator = make("coordinator", "Go to Coordinator", ["协调者"], "person.crop.circle", .swarm, "0", [.command, .option], needs: inSwarm) {
        $0.nav.member(0, $0.model)
        return nil
    }
    static let memberN = make("memberN", "Member 1…9", [], "number", .swarm, "1", [.command, .option], label: "⌥⌘1…9", listed: false) { _ in nil }
    static let goToMember = make("goToMember", "Go to Member", ["切换成员", "成员"], "person.2", .swarm,
                                 needs: { $0.swarm != nil }) { ctx in
        guard let swarm = ctx.swarm else { return nil }
        let nav = ctx.nav
        let looks = ctx.model.looks(of: swarm)
        let rows = swarm.members.compactMap { m -> Choice? in
            guard let conv = m.conversation, !m.isSubagent else { return nil }
            return Choice(id: conv, title: m.label, detail: m.activity.map { ctx.model.agentNames(plain($0)) }, look: looks[m.name] ?? Looks.member(m),
                          state: ctx.model.agentState(m), checked: conv == nav.focusedSessionID) {
                nav.openMember(conv)
                return nil
            }
        }
        return .pick("Go to Member", rows)
    }
    static let nextMember = make("nextMember", "Next Member", ["下一个成员"], "chevron.down", .swarm, .downArrow, [.command, .option], needs: inSwarm) {
        $0.nav.stepMember(1, $0.model)
        return nil
    }
    static let previousMember = make("previousMember", "Previous Member", ["上一个成员"], "chevron.up", .swarm, .upArrow, [.command, .option], needs: inSwarm) {
        $0.nav.stepMember(-1, $0.model)
        return nil
    }
    static let messageMember = make("messageMember", "Message Member", ["给成员发消息"], "at", .swarm, "2", [.command, .shift], needs: inSwarm) {
        $0.nav.keys.send(.messageMember)
        return nil
    }
    static let overview = make("overview", "Show Overview", ["概览"], "square.grid.2x2", .swarm, needs: inSwarm) { ctx in
        let nav = ctx.nav
        if nav.split {
            nav.showAgent(.members)
        } else {
            withAnimation(Nav.slide) { nav.drawer = .swarm }
        }
        return nil
    }
    static let board = make("board", "Show Board", ["消息板", "看板"], "text.bubble", .swarm, needs: inSwarm) {
        $0.nav.openBoard()
        return nil
    }
    static let reel = make("reel", "Show Progress Reel", ["进度", "截图"], "photo.stack", .swarm, needs: inSwarm) {
        $0.nav.openReel()
        return nil
    }
    static let artifact = make("artifact", "Open File", ["打开文件", "产物"], "doc.text", .swarm,
                               needs: { ctx in ctx.target.map { !ctx.model.artifacts(for: $0).isEmpty } ?? false }) { ctx in
        guard let id = ctx.target else { return nil }
        let nav = ctx.nav
        let rows = ctx.model.artifacts(for: id).map { a in
            Choice(id: a.relPath, title: a.name, detail: a.summary, symbol: "doc.text") {
                nav.openArtifact(a.relPath, in: id)
                return nil
            }
        }
        return .pick("Open File", rows)
    }
    static let newTab = make("newTab", "New Web Page", ["新网页", "浏览器"], "safari", .swarm, "t", needs: { $0.paneChat }) {
        $0.nav.openWeb(nil, in: $0.nav.active)
        return nil
    }
    static let closeTab = make("closeTab", "Close Subpage", ["关闭子页"], "xmark.square", .swarm, "w",
                               needs: { $0.paneChat && $0.nav.showPane && $0.nav.pane != .members }) { ctx in
        let nav = ctx.nav
        guard let scope = nav.active else { return nil }
        if case .web(let id) = nav.pane {
            nav.closeTab(.web(id), in: scope)
        } else if nav.pane.isAgent {
            nav.pane = .members
        } else {
            nav.closeContent()
        }
        return nil
    }

    // MARK: Message

    static let queue = make("queue", "Queue Message", ["排队发送"], "text.append", .message, .return) {
        $0.nav.keys.send(.queue)
        return nil
    }
    static let attach = make("attach", "Add Photos or Files", ["添加附件", "上传文件", "图片"], "paperclip", .message, "u") {
        $0.nav.keys.send(.attach)
        return nil
    }

    /// In the command center's order.
    static let all: [AppCommand] = [
        commandCenter, showCommands, newChat, instructions, plugins, settings, appearance, chatList, searchChats, members, details, messageBox, reportBug,
        nextChat, previousChat, chatN, back, forward, pin, rename, move, archive, avatar, changeModel, stop, copyID,
        coordinator, memberN, goToMember, nextMember, previousMember, messageMember, overview, board, reel, artifact, newTab, closeTab,
        queue, attach,
    ]
}

extension CommandContext {
    /// The models the target can switch to.
    var models: [ModelInfo] {
        guard let id = target else { return [] }
        if let own = model.details[id]?.state.models, !own.isEmpty { return own }
        return model.meta?.models ?? []
    }

    func currentModel(in models: [ModelInfo]) -> String? {
        guard let id = target else { return nil }
        for raw in [model.details[id]?.state.model, model.summary(id)?.model, model.member(for: id)?.member.model] {
            if let id = model.canonicalModelID(raw, in: models) { return id }
        }
        return nil
    }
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

/// The command center on screen: which list it starts in, and the agent it acts on.
struct PaletteRequest: Identifiable {
    var id = UUID()
    /// "" for agents and commands, ">" for commands, "@" for agents.
    var prefix = ""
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
    var palette: PaletteRequest?
    /// A step for the command center to open in, when a key ran a command that needs more (⌥⌘R).
    @ObservationIgnored var paletteStep: CommandStep?
    /// Screenshots: what the command center starts with typed (`-paletteQuery`).
    @ObservationIgnored var paletteQuery: String?
    var renaming: String?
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

    /// Opens the command center, or closes it when it is open in the same list.
    func openPalette(_ prefix: String = "", step: CommandStep? = nil) {
        if step == nil, let open = palette, open.prefix == prefix {
            palette = nil
            return
        }
        paletteStep = step
        palette = PaletteRequest(prefix: prefix)
    }
}

// MARK: Actions

extension Nav {
    /// The conversation on screen: the one picked from the list.
    var active: String? { current }

    /// True when a member chat is open in the right pane and was the last page clicked or focused.
    /// First responder alone cannot decide it: a click on a page's transcript leaves it on the other page's composer.
    var isPaneActive: Bool {
        guard paneMember != nil else { return false }
        if !split {
            return drawer == .swarm
        }
        return showPane && keys.paneFocused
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
        return [swarm.id] + swarm.members.filter { !$0.isSubagent }.compactMap(\.conversation)
    }

    /// The coordinator opens as the main chat wherever it is tapped (Overview, Board, a chat link,
    /// a shortcut). Workers, pinned or not, open as a page in the pane or the right drawer: a pin
    /// only gives a worker a row in the chat list (the user, 2026-11-30; until then a pinned worker
    /// jumped to the main chat).
    func opensInMain(_ conversation: String) -> Bool {
        guard let model = appModel, let swarmID = model.swarm(for: conversation)?.id else { return false }
        return conversation == swarmID
    }

    func openMember(_ conversation: String) {
        if conversation != current { RecentUse.note(conversation) }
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
        guard let id = current, !model.archived.contains(where: { $0.id == id }), let s = model.summary(id) else { return }
        organize(id, ["pinned": AppModel.pinValue(!s.isPinned)],
                 undo: ["pinned": AppModel.pinValue(s.isPinned, at: s.pinnedAt)], name: s.isPinned ? "Unpin" : "Pin", model)
    }

    func archive(_ model: AppModel) {
        guard let id = current else { return }
        let deferring = model.isInTurn(id)
        let ids = order(model)
        let next = ids.firstIndex(of: id).flatMap { i in i + 1 < ids.count ? ids[i + 1] : (i > 0 ? ids[i - 1] : nil) }
        organize(id, ["archived": true, "pinned": false], undo: ["archived": false], name: "Archive", model)
        if !deferring {
            if let next { open(next) } else { home() }
        }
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
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // Plain text only: the Format menu would take ⌘B, ⌘I and ⌘U.
        CommandGroup(replacing: .textFormatting) {}
        CommandGroup(replacing: .appSettings) {
            // Not through `item`: Settings opens with no chat window in front too.
            Button("Settings…") { model.openSettings(openWindow) }
                .keyboardShortcut(",", modifiers: .command)
        }
        CommandGroup(replacing: .newItem) {
            item(Cmd.newChat)
            item(Cmd.commandCenter)
            item(Cmd.showCommands)
            Divider()
            item(Cmd.attach)
        }
        CommandGroup(replacing: .help) {
            item(Cmd.reportBug)
        }
        CommandGroup(replacing: .sidebar) {
            item(Cmd.chatList)
            item(Cmd.searchChats)
            item(Cmd.members)
            item(Cmd.details)
            Divider()
            item(Cmd.instructions)
            item(Cmd.plugins)
        }
        CommandMenu("Chat") {
            item(Cmd.back)
            item(Cmd.forward)
            item(Cmd.nextChat)
            item(Cmd.previousChat)
            Menu("Go to Chat") {
                ForEach(1..<10) { n in
                    Button("Chat \(n)") { nav?.chat(n - 1, model) }
                        .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: .command)
                }
            }
            .disabled(nav == nil)
            Divider()
            item(Cmd.pin)
            item(Cmd.rename)
            item(Cmd.move)
            item(Cmd.archive)
            item(Cmd.changeModel)
            item(Cmd.copyID)
        }
        // Named "Agents": on Mac Catalyst a CommandMenu sharing the app's name collides with the
        // application menu and drops both this menu and Settings… (⌘,).
        CommandMenu("Agents") {
            item(Cmd.coordinator)
            Menu("Go to Member") {
                ForEach(1..<10) { n in
                    Button("Member \(n)") { nav?.member(n, model) }
                        .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: [.command, .option])
                }
            }
            .disabled(nav.map { !Cmd.coordinator.needs(context($0)) } ?? true)
            item(Cmd.nextMember)
            item(Cmd.previousMember)
            Divider()
            item(Cmd.messageMember)
            Divider()
            item(Cmd.newTab)
            item(Cmd.closeTab)
            item(Cmd.queue)
            item(Cmd.messageBox)
            item(Cmd.stop)
        }
    }

    /// The menu bar acts on the conversation the keyboard is in.
    private func context(_ nav: Nav) -> CommandContext {
        CommandContext(nav: nav, model: model, openWindow: openWindow, target: nav.focusedSessionID)
    }

    /// A command's menu item. A command that needs more (a name, a model) opens the command center there.
    private func item(_ c: AppCommand) -> some View {
        Button(c.title) {
            guard let nav else { return }
            if let step = c.run(context(nav)) { nav.keys.openPalette(">", step: step) }
        }
        .keyboardShortcut(c.key.map { KeyboardShortcut($0, modifiers: c.modifiers) })
        .disabled(nav.map { !c.needs(context($0)) } ?? true)
    }
}

// MARK: Window-level pieces

/// Hooks a window up to the menu bar, and hosts what the commands open over the whole window.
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
            .overlay {
                if let request = keys.palette {
                    CommandCenter(request: request, step: keys.paletteStep)
                        .id(request.id)
                        .environment(model)
                        .environment(nav)
                }
            }
            .onChange(of: undo, initial: true) { _, u in keys.undo = u }
            .task {
                // Screenshots: `-palette all` (or ">", "@") opens the command center at launch.
                if let prefix = UserDefaults.standard.string(forKey: "palette") {
                    try? await Task.sleep(for: .seconds(1.5))
                    keys.paletteQuery = UserDefaults.standard.string(forKey: "paletteQuery")
                    keys.openPalette(prefix == "all" ? "" : prefix)
                }
            }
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
            .onChange(of: keys.palette == nil) { _, closed in
                if closed { returnFocus(unless: paletteSearch) } else { paletteSearch = keys.searchFocus }
            }
            .onChange(of: overlayOpen) { _, open in
                if !open { returnFocus(unless: nil) }
            }
            // An attached keyboard can be reported only after the page asked (at launch, or plugged in
            // later): the cursor goes to the composer then.
            .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidConnect)) { _ in
                returnFocus(unless: nil)
            }
    }

    /// Search Chats run from the command center moves the cursor to the list's search field.
    @State private var paletteSearch: Int?

    /// A sheet or prompt over the window (the command center is watched by itself).
    private var overlayOpen: Bool {
        let keys = nav.keys
        var open = keys.details != nil || keys.picking != nil || keys.renaming != nil || keys.newSectionFor != nil
            || model.showSettings
#if targetEnvironment(macCatalyst)
        open = open || nav.step != nil
#endif
        return open
    }

    /// When the command center, a sheet or a prompt closes, the cursor goes back to the composer
    /// wherever typing needs no on-screen keyboard; its field is still first responder while it fades,
    /// so this goes by what the command did, not by who has the focus now.
    private func returnFocus(unless search: Int?) {
        guard HardwareKeyboard.isConnected else { return }
        DispatchQueue.main.async {
            guard nav.keys.palette == nil, !overlayOpen, search == nil || search == nav.keys.searchFocus else { return }
            nav.keys.send(.focus)
        }
    }
}
