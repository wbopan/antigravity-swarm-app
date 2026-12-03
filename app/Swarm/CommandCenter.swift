import SwiftUI

/// ⌘K: one field for every agent and every command (VS Code's command palette). Without a prefix it
/// mixes agents and commands; ">" keeps to commands, "@" to agents. Commands act on the agent shown
/// at the left of the field: the conversation the keyboard was in, or an agent picked with ⇥. A
/// command that needs more (a name, a model, a section) carries on in the same field.
struct CommandCenter: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    @Environment(\.openWindow) private var openWindow
    let request: PaletteRequest
    /// The step a key opened it in (⌥⌘R): Esc there closes it instead of going back.
    let step: CommandStep?

    @State private var query: String
    @State private var picked = 0
    @State private var target: String?
    @State private var stack: [CommandStep]
    @State private var queries: [String] = []
    @FocusState private var focused: Bool
    /// Recent use, read once when it opens so rows keep their places while he types.
    @State private var usage = RecentUse.all()
    private let now = Date().timeIntervalSince1970

    init(request: PaletteRequest, step: CommandStep?) {
        self.request = request
        self.step = step
        _stack = State(initialValue: step.map { [$0] } ?? [])
        if case .input(_, _, let initial, _)? = step {
            _query = State(initialValue: initial)
        } else {
            _query = State(initialValue: step == nil ? request.prefix : "")
        }
    }

    private struct Row: Identifiable {
        enum Kind {
            case agent(member: Bool)
            case command(AppCommand)
            case choice(Choice)
        }
        let id: String
        let kind: Kind
        let title: String
        /// More texts the query may match (a command's Chinese names).
        var aliases: [String] = []
        var relation: PaletteRank.Relation = .command
        var detail: String?
        var symbol: String?
        var look: Look?
        var state: AgentState?
        var checked = false
        var keys: String?
    }

    private var context: CommandContext {
        CommandContext(nav: nav, model: model, openWindow: openWindow, target: target)
    }

    private var baseDepth: Int { step == nil ? 0 : 1 }

    // MARK: Rows

    private var rows: [Row] {
        if let top = stack.last {
            guard case .pick(_, let choices) = top else { return [] }
            let all = choices.map { c in
                Row(id: c.id, kind: .choice(c), title: c.title, detail: c.detail, symbol: c.symbol,
                    look: c.look, state: c.state, checked: c.checked)
            }
            return ranked(all, query)
        }
        let mode = query.first.flatMap { ">@".contains($0) ? $0 : nil }
        let term = String(query.dropFirst(mode == nil ? 0 : 1)).trimmingCharacters(in: .whitespaces)
        let place = self.place
        var commands = mode == "@" ? [] : commandRows(place)
        // With nothing typed, only commands he used lately; every agent.
        if term.isEmpty { commands = commands.filter { usage[$0.id] != nil } }
        let agents = mode == ">" ? [] : agentRows(place, includeArchived: !term.isEmpty)
        return ranked(commands + agents, term)
    }

    /// `PaletteRank`'s order.
    private func ranked(_ rows: [Row], _ term: String) -> [Row] {
        let items = rows.map { row in
            var uses = 0
            if case .choice = row.kind {} else { uses = PaletteRank.usePoints(usage[row.id] ?? [], now: now) }
            return PaletteRank.Item(texts: [row.title] + row.aliases, relation: row.relation, uses: uses)
        }
        return PaletteRank.rank(items, query: term).map { rows[$0] }
    }

    /// Where it was opened: the agent at the left of the field, its group, the chat list's pins, and
    /// whether a page is on screen in the pane.
    private var place: PaletteRank.Place {
        var place = PaletteRank.Place(target: target)
        place.pinned = Set(model.sessions.filter(\.isPinned).map(\.id) + model.pinnedWorkers.values.flatMap { $0.map(\.id) })
        if let swarm = context.swarm {
            place.group = Set([swarm.id] + swarm.members.compactMap { $0.isSubagent ? nil : $0.conversation })
        }
        let paneOnScreen = (nav.split ? nav.showPane : nav.drawer == .swarm) && nav.current != nil && nav.page == nil
        switch nav.pane {
        case .web: place.pageOnScreen = paneOnScreen
        default: break
        }
        return place
    }

    private func commandRows(_ place: PaletteRank.Place) -> [Row] {
        let ctx = context
        return Cmd.all.filter { $0.listed && $0.needs(ctx) }.map { c in
            Row(id: "cmd:" + c.id, kind: .command(c), title: c.title(ctx), aliases: c.zh,
                relation: PaletteRank.relation(command: c.id, at: place), symbol: c.symbol, keys: c.glyphs)
        }
    }

    private func agentRows(_ place: PaletteRank.Place, includeArchived: Bool) -> [Row] {
        var out: [Row] = []
        var seen = Set<String>()
        if let id = nav.active, let swarm = model.swarm(for: id) {
            let looks = model.looks(of: swarm)
            for m in swarm.members {
                guard let conv = m.conversation, !m.isSubagent, seen.insert(conv).inserted else { continue }
                out.append(Row(id: conv, kind: .agent(member: true), title: m.label,
                               relation: PaletteRank.relation(agent: conv, archived: false, at: place), detail: m.activity.map(plain),
                               look: looks[m.name] ?? Looks.member(m), state: model.agentState(m)))
            }
        }
        let byID = Dictionary(model.sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for id in nav.order(model, skipFolded: false) where seen.insert(id).inserted {
            if let s = byID[id] {
                out.append(Row(id: id, kind: .agent(member: false), title: plain(s.title),
                               relation: PaletteRank.relation(agent: id, archived: false, at: place), detail: s.folderName,
                               look: model.look(of: s.id), state: model.agentState(s.id)))
            } else {
                let agent = AgentFacts(id: id, model: model)
                out.append(Row(id: id, kind: .agent(member: false), title: agent.name,
                               relation: PaletteRank.relation(agent: id, archived: false, at: place), look: agent.look))
            }
        }
        if includeArchived {
            for s in model.archived where seen.insert(s.id).inserted {
                out.append(Row(id: s.id, kind: .agent(member: false), title: plain(s.title),
                               relation: .archived, detail: "Archived",
                               look: model.look(of: s.id)))
            }
        }
        return out
    }

    // MARK: View

    var body: some View {
        let rows = rows
        GeometryReader { geo in
            ZStack(alignment: .top) {
                Color.black.opacity(0.12)
                    .ignoresSafeArea()
                    .onTapGesture { close() }
                card(rows, maxList: min(440, geo.size.height * 0.62))
                    .frame(width: min(640, geo.size.width - 24))
                    .padding(.top, nav.split ? min(80, geo.size.height * 0.1) : 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .onAppear {
            target = nav.focusedSessionID
            if let q = nav.keys.paletteQuery { query += q; nav.keys.paletteQuery = nil }
            if case .pick(_, let choices)? = stack.last { picked = choices.firstIndex(where: \.checked) ?? 0 }
            focused = true
        }
        .onChange(of: query) { _, _ in
            if case .pick? = stack.last, query.isEmpty { return }
            picked = 0
        }
    }

    private func card(_ rows: [Row], maxList: CGFloat) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                lead
                TextField(placeholder, text: $query)
                    .font(.ui(size: 18))
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($focused)
                    .onSubmit { submit(rows) }
                    .onKeyPress(.downArrow) { move(1, rows); return .handled }
                    .onKeyPress(.upArrow) { move(-1, rows); return .handled }
                    // ⌃N and ⌃P, as ↓ and ↑ (the user moves through every list with them).
                    .onKeyPress(phases: .down) { press in
                        guard press.modifiers.contains(.control), !press.modifiers.contains(.command) else { return .ignored }
                        switch press.key.character {
                        case "n", "\u{0E}": move(1, rows); return .handled
                        case "p", "\u{10}": move(-1, rows); return .handled
                        default: return .ignored
                        }
                    }
                    .onKeyPress(.tab) { retarget(rows) ? .handled : .ignored }
                    .onKeyPress(.escape) { back(closing: true); return .handled }
                    .onKeyPress(.delete) {
                        guard query.isEmpty else { return .ignored }
                        back(closing: false)
                        return .handled
                    }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            if !rows.isEmpty {
                Divider()
                list(rows)
                    .frame(height: min(CGFloat(rows.count) * 40 + 12, maxList))
            } else if !isInput, !query.isEmpty {
                Divider()
                Text("No Results")
                    .font(.ui(size: 14))
                    .foregroundStyle(Color.ink2)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
        }
        .glassPanel(.rect(cornerRadius: Corner.card))
        .shadow(color: .black.opacity(0.18), radius: 24, y: 10)
        .background {
            // Esc closes it wherever the focus is.
            Button("Close") { back(closing: true) }.keyboardShortcut(.cancelAction).hidden()
        }
    }

    /// The agent commands act on, or the step's title.
    @ViewBuilder
    private var lead: some View {
        if let top = stack.last {
            Text(title(top))
                .font(.ui(size: 14, weight: .medium))
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.07), in: Capsule())
                .fixedSize()
        } else if let target, query.first != "@" {
            let agent = AgentFacts(id: target, model: model)
            HStack(spacing: 5) {
                AgentIcon(look: agent.look, size: 16)
                Text(agent.name).font(.ui(size: 14, weight: .medium)).lineLimit(1)
            }
            .padding(.leading, 5)
            .padding(.trailing, 9)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.07), in: Capsule())
            .frame(maxWidth: 180, alignment: .leading)
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func list(_ rows: [Row]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { i, row in
                        Button { picked = i; submit(rows) } label: { rowView(row, selected: i == picked) }
                            .buttonStyle(.plain)
                            .id(row.id)
                    }
                }
                .padding(6)
            }
            .scrollIndicators(.automatic)
            .onChange(of: picked) { _, p in if p < rows.count { proxy.scrollTo(rows[p].id) } }
        }
    }

    private func rowView(_ row: Row, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Group {
                if let look = row.look {
                    AgentIcon(look: look, size: 18, state: row.state)
                } else if let symbol = row.symbol {
                    Image(systemName: symbol).font(.system(size: 14)).foregroundStyle(Color.ink2)
                } else {
                    Color.clear
                }
            }
            .frame(width: 22, height: 22)
            Text(row.title).font(.ui(size: 15)).lineLimit(1)
            if let detail = row.detail {
                model.agentText(detail, size: 13).font(.ui(size: 13)).foregroundStyle(Color.ink2).lineLimit(1)
            }
            Spacer(minLength: 8)
            if row.checked {
                Image(systemName: "checkmark").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.accentColor)
            }
            if let keys = row.keys {
                Text(keys).font(.ui(size: 13).monospacedDigit()).foregroundStyle(Color.ink2)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 40)
        .background(selected ? Color.accentColor.opacity(0.18) : .clear, in: .rect(cornerRadius: Corner.row))
        .hitArea(.rect)
    }

    private var isInput: Bool {
        if case .input? = stack.last { return true }
        return false
    }

    private var placeholder: String {
        switch stack.last {
        case .input(_, let placeholder, _, _)?: placeholder
        case .pick?: "Search"
        case nil: "Agents and Commands"
        }
    }

    private func title(_ step: CommandStep) -> String {
        switch step {
        case .pick(let title, _), .input(let title, _, _, _): title
        }
    }

    // MARK: Actions

    private func move(_ by: Int, _ rows: [Row]) {
        guard !rows.isEmpty else { return }
        picked = (picked + by + rows.count) % rows.count
    }

    private func submit(_ rows: [Row]) {
        if case .input(_, _, _, let commit)? = stack.last {
            close()
            commit(query)
            return
        }
        guard picked < rows.count else { return }
        let row = rows[picked]
        switch row.kind {
        case .agent(let member):
            close()
            if member {
                nav.openMember(row.id)
            } else {
                nav.open(row.id)
                nav.close()
            }
        case .command(let command):
            RecentUse.note(row.id)
            let ctx = context
            // Off screen first: a command may open a sheet or move the focus.
            if let next = command.run(ctx) { push(next) } else { close() }
        case .choice(let choice):
            if let next = choice.run() { push(next) } else { close() }
        }
    }

    private func push(_ next: CommandStep) {
        queries.append(query)
        stack.append(next)
        switch next {
        case .input(_, _, let initial, _):
            query = initial
        case .pick(_, let choices):
            query = ""
            picked = choices.firstIndex(where: \.checked) ?? 0
        }
    }

    /// Esc and ⌫ in an empty field: back out of a step; at the top Esc closes and ⌫ points the
    /// commands back at the conversation the keyboard was in.
    private func back(closing: Bool) {
        if stack.count > baseDepth {
            stack.removeLast()
            query = queries.popLast() ?? request.prefix
            picked = 0
        } else if closing {
            close()
        } else if target != nav.focusedSessionID {
            target = nav.focusedSessionID
        }
    }

    /// ⇥ on an agent: commands now act on it.
    private func retarget(_ rows: [Row]) -> Bool {
        guard stack.isEmpty, picked < rows.count, case .agent = rows[picked].kind else { return false }
        target = rows[picked].id
        query = ">"
        return true
    }

    private func close() {
        nav.keys.palette = nil
        nav.keys.paletteStep = nil
    }
}
