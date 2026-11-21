import SwiftUI

/// Every conversation in one list: pinned first, then the user's own sections, then the rest.
struct ThreadsView: View {
    @Environment(AppModel.self) private var model
    let selection: String?
    let open: (String) -> Void
    let newChat: () -> Void
    /// A column that is always visible (iPad, Mac): the system's sidebar look and selection.
    var sidebar = false
    @State private var query = ""
    @State private var renaming: SessionSummary?
    @State private var sectionFor: SessionSummary?
    @State private var renamingSection: String?
    @State private var name = ""
    @Environment(Nav.self) private var nav
    @FocusState private var searching: Bool

    private var filtered: [SessionSummary] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return model.sessions }
        return model.sessions.filter {
            $0.title.localizedCaseInsensitiveContains(q) || $0.preview.localizedCaseInsensitiveContains(q)
                || ($0.cwd ?? "").localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        let all = filtered
        let pinned = all.filter(\.isPinned)
        let rest = all.filter { !$0.isPinned }
        List {
            if !pinned.isEmpty {
                Section { rows(pinned) } header: { header("Pinned", icon: "keep") }
            }
            ForEach(model.sections, id: \.self) { section in
                let mine = rest.filter { $0.section == section }
                if !mine.isEmpty {
                    Section { rows(mine) } header: {
                        header("\(section) \(mine.count)", icon: nil)
                            .contextMenu {
                                Button("Rename") {
                                    name = section
                                    renamingSection = section
                                }
                                Button("Delete Section", role: .destructive) { Task { await model.deleteSection(section) } }
                            }
                    }
                }
            }
            let loose = rest.filter { $0.section == nil || !model.sections.contains($0.section ?? "") }
            if !loose.isEmpty {
                Section { rows(loose) } header: { header("Recent", icon: nil) }
            }
        }
        .modifier(ListLook(sidebar: sidebar))
        .overlay {
            if !model.loadedOnce, model.lastError == nil {
                ProgressView()
            } else if model.loadedOnce, model.sessions.isEmpty {
                ContentUnavailableView("No chats yet", image: Sym.asset("chat_bubble"))
            } else if let e = model.lastError, !model.connected, model.sessions.isEmpty {
                ContentUnavailableView("Not connected", image: Sym.asset("sync"), description: Text(e))
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { settingsRow }
        .searchable(text: $query)
        .searchFocused($searching)
        .onChange(of: nav.keys.searchFocus) { _, _ in searching = true }
        .navigationTitle("Chats")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { try? await model.refreshList() }
        .toolbar {
            // Not the primary action: on the Mac that one is drawn as a filled accent button.
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: newChat) { RoundIcon(symbol: "edit_square") }
                    .accessibilityLabel("New chat")
            }
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Title", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("OK") {
                if let s = renaming { Task { await model.organize(s.id, ["title": name]) } }
            }
        }
        .alert("New Section", isPresented: Binding(get: { sectionFor != nil }, set: { if !$0 { sectionFor = nil } })) {
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("OK") {
                let section = name.trimmingCharacters(in: .whitespaces)
                if let s = sectionFor, !section.isEmpty { Task { await model.organize(s.id, ["section": section]) } }
            }
        }
        .alert("Rename Section", isPresented: Binding(get: { renamingSection != nil }, set: { if !$0 { renamingSection = nil } })) {
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("OK") {
                if let old = renamingSection { Task { await model.renameSection(old, to: name) } }
            }
        }
    }

    /// Settings stay at the foot of the list, reachable from any screen.
    private var settingsRow: some View {
        Button { model.showSettings = true } label: {
            HStack(spacing: 10) {
                Sym("settings", size: 18)
                Text("Settings").font(.ui(size: 15))
                Spacer(minLength: 0)
            }
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    @ViewBuilder
    private func header(_ title: String, icon: String?) -> some View {
        if sidebar {
            // The sidebar's own section title: small, bold, secondary.
            Text(title).textCase(nil)
        } else {
            HStack(spacing: 4) {
                if let icon { Sym(icon, size: 14) }
                Text(title).font(.ui(size: 14))
            }
            .foregroundStyle(Color.ink2)
            .textCase(nil)
        }
    }

    @ViewBuilder
    private func rows(_ sessions: [SessionSummary]) -> some View {
        ForEach(sessions) { s in
            if sidebar {
                SidebarRow(session: s, selected: s.id == selection, open: { open(s.id) }) { menu(s) }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 1, leading: 10, bottom: 1, trailing: 10))
                    .listRowSeparator(.hidden)
                    .contextMenu { menu(s) }
            } else {
                Button { open(s.id) } label: { ThreadRow(session: s, compact: false) }
                    .buttonStyle(.plain)
                    .listRowBackground(s.id == selection ? Color.bubble : Color.paper)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 2, leading: 20, bottom: 2, trailing: 20))
                    .contextMenu { menu(s) }
            }
        }
    }

    @ViewBuilder
    private func menu(_ s: SessionSummary) -> some View {
        Button(s.isPinned ? "Unpin" : "Pin") { Task { await model.organize(s.id, ["pinned": !s.isPinned]) } }
        Button("Rename") {
            name = s.title
            renaming = s
        }
        Menu("Move to Section") {
            ForEach(model.sections, id: \.self) { section in
                Button(section) { Task { await model.organize(s.id, ["section": section]) } }
            }
            Button("New Section") {
                name = ""
                sectionFor = s
            }
            if s.section != nil {
                Button("Remove from Section") { Task { await model.organize(s.id, ["section": NSNull()]) } }
            }
        }
        Button("Archive") { Task { await model.organize(s.id, ["archived": true]) } }
        Button("Copy ID") { UIPasteboard.general.string = s.id }
    }
}

/// The drawer on iPhone paints its own background; a sidebar column keeps the system material.
private struct ListLook: ViewModifier {
    let sidebar: Bool

    func body(content: Content) -> some View {
        if sidebar {
            content.listStyle(.sidebar)
        } else {
            content.listStyle(.plain).scrollContentBackground(.hidden).background(Color.paper)
        }
    }
}

struct ThreadRow: View {
    let session: SessionSummary
    let compact: Bool
    /// Sidebar rows sit closer together and use the sidebar's text size.
    var dense = false

    var body: some View {
        let m = Metrics(dense: dense)
        HStack(alignment: .top, spacing: m.gap) {
            StateGlyph(session: session).scaleEffect(m.glyph).frame(width: 20 * m.glyph, height: 20 * m.glyph).padding(.top, 1)
            VStack(alignment: .leading, spacing: dense ? 1 : 3) {
                Text(plain(session.title)).font(.system(size: m.title)).foregroundStyle(Color.primary).lineLimit(1)
                if !session.preview.isEmpty {
                    Text(plain(session.preview)).font(.system(size: m.small))
                        .foregroundStyle(session.waitingOnYou ? Color.orange : Color.ink2).lineLimit(1)
                }
                if !compact, let n = session.members, n > 0 {
                    let label = (session.busy ?? 0) > 0 ? "\(n) agents, \(session.busy ?? 0) working" : (n == 1 ? "1 agent" : "\(n) agents")
                    if dense {
                        HStack(spacing: 4) {
                            SwarmMark(size: m.small + 1)
                            Text(label).font(.system(size: m.small))
                        }
                        .foregroundStyle(Color.ink2)
                        .padding(.top, 1)
                    } else {
                        HStack(spacing: 6) {
                            SwarmMark(size: 16)
                            Text(label).font(.ui(size: 13))
                        }
                        .padding(.leading, 8).padding(.trailing, 10)
                        .frame(height: 28)
                        .background(Color.bubble, in: .capsule)
                        .padding(.top, 4)
                    }
                }
            }
            Spacer(minLength: 8)
            Text(ago(session.updated)).font(.system(size: m.small)).foregroundStyle(Color.ink2).padding(.top, 1)
        }
        .padding(.vertical, dense ? 3 : 9)
        .contentShape(.rect)
    }
}

/// Text sizes of a chat row: the drawer on iPhone, and a sidebar, which on the Mac follows the
/// Mac's smaller sidebar type.
private struct Metrics {
    let title: CGFloat, small: CGFloat, glyph: CGFloat, gap: CGFloat

    init(dense: Bool) {
#if targetEnvironment(macCatalyst)
        let mac = true
#else
        let mac = false
#endif
        switch (dense, mac) {
        case (true, true): (title, small, glyph, gap) = (13, 11, 0.7, 8)
        case (true, false): (title, small, glyph, gap) = (15, 13, 0.85, 10)
        default: (title, small, glyph, gap) = (17, 14, 1, 12)
        }
    }
}

/// A chat in the iPad and Mac sidebar: an icon column that carries the state (a spinner while it
/// works, an orange dot when it waits on you), the title, and one grey line of the latest news.
/// Pointing at it shows the time, the agents' line colors and a menu.
struct SidebarRow<Items: View>: View {
    @Environment(AppModel.self) private var model
    let session: SessionSummary
    let selected: Bool
    let open: () -> Void
    @ViewBuilder let items: () -> Items
    @State private var hovering = false

    private var swarm: SwarmDetail? { session.members ?? 0 > 0 ? model.swarm(for: session.id) : nil }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                icon.frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(plain(session.title)).font(.ui(size: 16, weight: selected ? .semibold : .regular))
                        .foregroundStyle(Color.primary).lineLimit(1)
                    if !news.isEmpty {
                        Text(plain(news)).font(.ui(size: 14)).foregroundStyle(Color.ink2).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if hovering {
                    HStack(spacing: 6) {
                        Text(ago(session.updated)).font(.ui(size: 14)).foregroundStyle(Color.ink2)
                        Menu { items() } label: {
                            Sym("more_horiz", size: 16).foregroundStyle(Color.primary.opacity(0.75))
                                .frame(width: 22, height: 22)
                                .background(Color(.systemFill), in: .rect(cornerRadius: 6))
                        }
                        .modifier(QuietMenu())
                        .accessibilityLabel("More")
                    }
                } else {
                    status.frame(width: 16, height: 16)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: Self.height)
            .background(selected ? Color(.systemFill) : hovering ? Color(.tertiarySystemFill) : .clear, in: .rect(cornerRadius: 9))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .onChange(of: selected ? session.updated : nil, initial: true) { _, _ in
            if selected { model.markSeen(session) }
        }
    }

#if targetEnvironment(macCatalyst)
    private static var height: CGFloat { 48 }
#else
    private static var height: CGFloat { 58 }
#endif

    private var icon: some View {
        Sym(session.members ?? 0 > 0 || session.swarm != nil ? "hive" : "chat_bubble", size: 18)
            .foregroundStyle(session.members ?? 0 > 0 ? Color.primary : Color.ink2)
    }

    /// One mark on the right: working, waiting on you, or something new since it was last open.
    @ViewBuilder private var status: some View {
        if session.working || session.busy ?? 0 > 0 {
            ProgressView().controlSize(.mini)
        } else if session.waitingOnYou {
            Circle().fill(Color.orange).frame(width: 8, height: 8).accessibilityLabel("Waiting on you")
        } else if !selected && model.isUnread(session) {
            Circle().fill(Color.accentColor).frame(width: 8, height: 8).accessibilityLabel("Unread")
        }
    }

    /// The busiest agent's current step for a swarm, otherwise the last thing said.
    private var news: String {
        if let busy = swarm?.members.first(where: { $0.state == "working" }), let a = busy.activity, !a.isEmpty {
            return "\(busy.name) \(a)"
        }
        return session.preview
    }

}
