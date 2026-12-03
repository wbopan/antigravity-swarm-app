import SwiftUI

/// Every conversation in one list: pinned first, then the user's own sections, then the rest, then
/// the archive (folded until he opens it). Each section folds from its header.
struct ThreadsView: View {
    @Environment(AppModel.self) private var model
    let open: (String) -> Void
    let newChat: () -> Void
    /// A column that is always visible (iPad, Mac): the system's sidebar look and selection.
    var sidebar = false
    @State private var query = ""
    @State private var renamingSection: String?
    @State private var name = ""
    @Environment(Nav.self) private var nav
    /// The chat in the main column. Read here, not passed in: the split view's sidebar closure is
    /// not re-run when `nav.current` changes, so a passed-in value kept the launch selection and
    /// the iPad and Mac sidebars never moved their highlight.
    private var selection: String? { nav.current }
    @FocusState private var searching: Bool
    /// The sidebar list keeps its own side margin, so these insets put a row's highlight on the
    /// search field's edges. Measured: on the Mac the field spans 8–336pt and the margin is 10.5pt;
    /// on the iPad the margin already matches the field (16pt).
#if targetEnvironment(macCatalyst)
    private static let rowSide: CGFloat = -2.5
#else
    private static let rowSide: CGFloat = 0
#endif

    private var filtered: [SessionSummary] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return model.sessions }
        return model.sessions.filter {
            Fuzzy.score(q, plain($0.title)) != nil || $0.preview.localizedCaseInsensitiveContains(q)
                || ($0.cwd ?? "").localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        let _ = Perf.count("body.ThreadsView")
        let all = filtered
        let pinned = all.filter(\.isPinned)
        let rest = all.filter { !$0.isPinned }
        chatList(all: all, pinned: pinned, rest: rest)
            .onAppear {
                if sidebar { nav.keys.sidebarVisible = true }
            }
            .onDisappear {
                if sidebar { nav.keys.sidebarVisible = false }
            }
        .searchable(text: $query)
        .searchFocused($searching)
        .onChange(of: nav.keys.searchFocus) { _, _ in searching = true }
        .navigationTitle("Chats")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { try? await model.refreshList() }
        // Settings and New Chat float at the sidebar's foot, over the list's soft bottom edge. No
        // command center button: it opens from ⌘K, and without a keyboard it is not called up from
        // the interface (the user, 2026-12-01).
        .modifier(FootChrome(sidebar: sidebar, newChat: newChat))
        .textPrompt("Rename Section", isPresented: Binding(get: { renamingSection != nil }, set: { if !$0 { renamingSection = nil } }),
                    text: $name, placeholder: "Name") {
            if let old = renamingSection { Task { await model.renameSection(old, to: name) } }
        }
    }

    /// Sections he folded (and Archived when he opened it, since it starts folded), kept across launches.
    @AppStorage("sidebarFolds") private var foldsRaw = ""

    private var searchingNow: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    private func isExpanded(_ key: String) -> Bool {
        if searchingNow { return true }
        let toggled = foldsRaw.split(separator: "\n").contains { $0 == key }
        return key == "archived" ? toggled : !toggled
    }

    private func toggle(_ key: String) {
        var keys = foldsRaw.split(separator: "\n").map(String.init)
        if let i = keys.firstIndex(of: key) { keys.remove(at: i) } else { keys.append(key) }
        withAnimation(Motion.standard) { foldsRaw = keys.joined(separator: "\n") }
    }

    private var archivedFiltered: [SessionSummary] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return model.archived }
        return model.archived.filter {
            Fuzzy.score(q, plain($0.title)) != nil || ($0.cwd ?? "").localizedCaseInsensitiveContains(q)
        }
    }

    @ViewBuilder
    private func chatList(all: [SessionSummary], pinned: [SessionSummary], rest: [SessionSummary]) -> some View {
        let archived = archivedFiltered
        List {
            Section {
                ForEach(Page.allCases, id: \.self) { page in
                    PageRow(page: page, selected: nav.page == page) {
                        guard !nav.isIgnoringDrawerTap else { return }
                        nav.openPage(page)
                    }
                    .modifier(RowChrome(sidebar: sidebar, side: Self.rowSide))
                }
            }
            if !pinned.isEmpty {
                foldable("Pinned", key: "pinned") { rows(pinned) }
            }
            ForEach(model.sections, id: \.self) { section in
                let mine = rest.filter { $0.section == section }
                if !mine.isEmpty {
                    foldable(section, key: "section:" + section, menu: {
                        Button {
                            name = section
                            renamingSection = section
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                        Button(role: .destructive) { Task { await model.deleteSection(section) } } label: {
                            Label("Delete Section", systemImage: "trash")
                        }
                    }) { rows(mine) }
                }
            }
            let loose = rest.filter { $0.section == nil || !model.sections.contains($0.section ?? "") }
            if !loose.isEmpty {
                foldable("Recent", key: "recent") { rows(loose) }
            }
            if !archived.isEmpty {
                foldable("Archived", key: "archived") {
                    ForEach(archived) { s in
                        SidebarRow(session: s, selected: s.id == selection, sidebar: sidebar, open: {
                            guard !nav.isIgnoringDrawerTap else { return }
                            open(s.id)
                        }) { AgentMenu(id: s.id) }
                            .modifier(RowChrome(sidebar: sidebar, side: Self.rowSide))
                            .contextMenu { AgentMenu(id: s.id) }
                    }
                }
            }
        }
        .modifier(ListLook(sidebar: sidebar))
        .environment(\.defaultMinListRowHeight, 0)
        .environment(\.defaultMinListHeaderHeight, 0)
        .overlay {
            if !model.loadedOnce, model.lastError == nil {
                WaitSpinner()
            } else if model.loadedOnce, model.sessions.isEmpty, model.archived.isEmpty {
                ContentUnavailableView("No chats yet", systemImage: "bubble.left")
            } else if let e = model.lastError, !model.connected, model.sessions.isEmpty {
                ContentUnavailableView("Not connected", systemImage: "network.slash", description: Text(e))
            } else if searchingNow, all.isEmpty, archived.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
    }

    /// A section whose header folds it, like the sections of a Finder or Mail sidebar.
    private func foldable<Content: View, MenuItems: View>(
        _ title: String, key: String,
        @ViewBuilder menu: () -> MenuItems = { EmptyView() },
        @ViewBuilder content: () -> Content
    ) -> some View {
        let expanded = isExpanded(key)
        return Section {
            if expanded { content() }
        } header: {
            SectionHeader(title: title, expanded: expanded, sidebar: sidebar) { toggle(key) }
                .contextMenu { menu() }
        }
    }

    @ViewBuilder
    private func rows(_ sessions: [SessionSummary]) -> some View {
        ForEach(sessions) { s in
            let pins = model.pinnedWorkers[s.id] ?? []
            // A worker in the main column lights its own row when pinned, else its coordinator's.
            let ownerOfSelection = selection.flatMap { model.swarm(for: $0)?.id }
            let selectsCoordinator = s.id == selection
                || (ownerOfSelection == s.id && !pins.contains { $0.id == selection })
            SidebarRow(session: s, selected: selectsCoordinator, sidebar: sidebar, open: {
                guard !nav.isIgnoringDrawerTap else { return }
                open(s.id)
            }) { AgentMenu(id: s.id) }
                .modifier(RowChrome(sidebar: sidebar, side: Self.rowSide))
                .contextMenu { AgentMenu(id: s.id) }
            ForEach(pins, id: \.id) { pin in
                PinnedWorkerRow(
                    pin: pin,
                    swarmID: s.id,
                    selected: selection == pin.id
                ) {
                    guard !nav.isIgnoringDrawerTap else { return }
                    nav.openInMain(pin.id)
                }
                .modifier(RowChrome(sidebar: sidebar, side: Self.rowSide))
                .contextMenu { AgentMenu(id: pin.id) }
            }
        }
    }
}

/// Where the foot goes. The iPhone drawer uses the system's bottom bar, with the search field
/// between the buttons (where the system already put it), as in Mail and Notes. The iPad and Mac
/// sidebar keep the search field at the top, which a system bottom bar takes away on the iPad, so
/// they float `SidebarFoot` over the list fading out behind it.
private struct FootChrome: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    @Environment(\.openWindow) private var openWindow
    let sidebar: Bool
    let newChat: () -> Void

    func body(content: Content) -> some View {
#if targetEnvironment(macCatalyst)
        fadingFoot(content)
#else
        if sidebar {
            // The iPad root ignores the keyboard outside the split view, but the sidebar column is a
            // UIKit container of its own: an external keyboard's shortcut bar still lifted the foot
            // while the composer had focus (app-bugs#5).
            fadingFoot(content)
                .ignoresSafeArea(.keyboard, edges: .bottom)
        } else {
            content.toolbar {
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        guard !nav.isIgnoringDrawerTap else { return }
                        model.openSettings(openWindow)
                    } label: { RoundIcon(symbol: "gearshape") }
                        .buttonBorderShape(.circle)
                        .accessibilityLabel("Settings")
                }
                ToolbarSpacer(.flexible, placement: .bottomBar)
                DefaultToolbarItem(kind: .search, placement: .bottomBar)
                ToolbarSpacer(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Button(action: newChat) { RoundIcon(symbol: "square.and.pencil") }
                        .buttonBorderShape(.circle)
                        .accessibilityLabel("New chat")
                }
            }
        }
#endif
    }

    /// Top of the foot, in global coordinates, once laid out.
    @State private var footTop: CGFloat?

    /// The sidebar's foot over the list, which fades out behind it like the chat behind the
    /// composer (`.composer-mask`). The system's scroll edge effect drew a hard-edged blur band in
    /// a sidebar (app-bugs#7, "非常突兀"), and the column's background (glass, vibrancy) has no
    /// color a gradient could end in, so the rows themselves fade to transparent instead.
    private func fadingFoot(_ content: Content) -> some View {
        content
            .scrollEdgeEffectHidden(true, for: .bottom)
            .mask {
                GeometryReader { g in
                    let top = (footTop ?? .greatestFiniteMagnitude) - g.frame(in: .global).minY
                    Self.fade(height: g.size.height, top: top)
                }
                .ignoresSafeArea()
            }
            .safeAreaBar(edge: .bottom) {
                SidebarFoot(newChat: newChat)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { footTop = $0 }
            }
    }

    /// Opaque down to a row's height above the foot, then eased to clear at the buttons' bottom
    /// edge, so the rows still show faintly behind the buttons.
    private static func fade(height: CGFloat, top: CGFloat) -> LinearGradient {
        let h = max(height, 1)
        let start = min(max((top - PaneSafariBar.circleSize) / h, 0), 1)
        let end = min(max((top + PaneSafariBar.circleSize) / h, start), 1)
        let at = { (f: CGFloat) in start + (end - start) * f }
        return LinearGradient(stops: [
            .init(color: .black, location: start),
            .init(color: .black.opacity(0.84), location: at(0.25)),
            .init(color: .black.opacity(0.5), location: at(0.55)),
            .init(color: .black.opacity(0.16), location: at(0.82)),
            .init(color: .clear, location: end),
        ], startPoint: .top, endPoint: .bottom)
    }
}

/// The iPad and Mac sidebar's foot: Settings at the left, New Chat at the right, round glass buttons
/// over the list fading out behind them (`FootChrome.fadingFoot`).
private struct SidebarFoot: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    @Environment(\.openWindow) private var openWindow
    let newChat: () -> Void

    var body: some View {
        HStack {
            button("gearshape", label: "Settings") { model.openSettings(openWindow) }
            Spacer(minLength: 0)
            button("square.and.pencil", label: "New chat", action: newChat)
        }
        .padding(.horizontal, PaneSafariBar.horizontalPad)
        .padding(.bottom, PaneSafariBar.bottomPad)
    }

    private func button(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button {
            guard !nav.isIgnoringDrawerTap else { return }
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: PaneSafariBar.iconSize, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: PaneSafariBar.circleSize, height: PaneSafariBar.circleSize)
                .glassControl(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// A pinned worker, indented under its coordinator's row: picking it opens it in the main column.
private struct PinnedWorkerRow: View {
    @Environment(AppModel.self) private var model
    let pin: AppModel.PinnedWorker
    let swarmID: String
    let selected: Bool
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        let _ = Perf.count("body.PinnedWorkerRow")
        let members = model.swarms[swarmID]?.members ?? []
        let member = members.first { $0.conversation == pin.id }
        let look = model.look(of: pin.id)
        let name = member?.label ?? pin.name
        let unread = !selected && model.isUnread(pin)
        Button(action: open) {
            HStack(spacing: RowMetrics.gap) {
                AgentIcon(look: look, size: RowMetrics.workerIcon,
                          state: model.agentState(pin.id),
                          unread: unread, spinner: true)
                Text(name)
                    .font(.ui(size: 17, weight: unread ? .semibold : .regular))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            // The worker's icon sits under its coordinator's title.
            .padding(.leading, RowMetrics.titleInset)
            .padding(.trailing, RowMetrics.trailing)
            .frame(minHeight: RowMetrics.workerHeight)
            .hitArea(.rect)
        }
#if targetEnvironment(macCatalyst)
        .buttonStyle(.plain)
#else
        .buttonStyle(.borderless)
#endif
        .background(RowMetrics.fill(selected: selected, hovering: hovering), in: .rect(cornerRadius: RowMetrics.radius))
        .onHover { hovering = $0 }
        .onChange(of: selected ? pin.unreadAt : nil, initial: true) { _, _ in
            if selected, NotificationManager.shared.isAppActive {
                model.markRead(pin.id)
            }
        }
        .accessibilityLabel(pin.asking == true ? "\(name), waiting on you" : unread ? "\(name), unread" : name)
    }
}

/// The drawer on iPhone paints its own background; a sidebar column keeps the system material.
private struct ListLook: ViewModifier {
    let sidebar: Bool

    func body(content: Content) -> some View {
        if sidebar {
            content.listStyle(.sidebar).listSectionSpacing(RowMetrics.sectionGap)
        } else {
            content.listStyle(.plain).scrollContentBackground(.hidden).background(Color.paper)
        }
    }
}

/// Every chat row's list chrome: no system background or separator, our own tight insets.
private struct RowChrome: ViewModifier {
    let sidebar: Bool
    let side: CGFloat

    func body(content: Content) -> some View {
        content
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 1, leading: sidebar ? side : 8, bottom: 1, trailing: sidebar ? side : 8))
            .listRowSeparator(.hidden)
    }
}

/// Memory or Plugins at the top of the chat list: a symbol where a chat has its avatar, and the name.
private struct PageRow: View {
    let page: Page
    let selected: Bool
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 0) {
                Image(systemName: page.symbol)
                    .font(.system(size: RowMetrics.icon * 0.62, weight: .regular))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: RowMetrics.icon, height: RowMetrics.icon)
                    .padding(.leading, RowMetrics.lead)
                Text(page.title)
                    .font(.ui(size: 17))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .padding(.leading, RowMetrics.gap)
                Spacer(minLength: 6)
            }
            .padding(.trailing, RowMetrics.trailing)
            .frame(minHeight: RowMetrics.height)
            .hitArea(.rect)
        }
#if targetEnvironment(macCatalyst)
        .buttonStyle(.plain)
#else
        .buttonStyle(.borderless)
#endif
        .background(RowMetrics.fill(selected: selected, hovering: hovering), in: .rect(cornerRadius: RowMetrics.radius))
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The sizes of the chat list, one place for both row kinds so their columns line up.
enum RowMetrics {
#if targetEnvironment(macCatalyst)
    // TestFlight's Mac sidebar (the user, 2026-11-27): 36 pt rows, 22 pt icons, 14 pt text.
    static let icon: CGFloat = 22
    static let workerIcon: CGFloat = 18
    static let height: CGFloat = 36
    static let workerHeight: CGFloat = 32
    static let radius: CGFloat = Corner.row
    static let spinner: CGFloat = 14
    static let sectionGap: CGFloat = 12
#else
    static let icon: CGFloat = 30
    static let workerIcon: CGFloat = 24
    static let height: CGFloat = 44
    static let workerHeight: CGFloat = 40
    static let radius: CGFloat = Corner.tile
    static let spinner: CGFloat = 17
    static let sectionGap: CGFloat = 12
#endif
    /// Room ahead of the icon (the unread and question dots sit on the avatar).
    static let lead: CGFloat = 6
    static let gap: CGFloat = 10
    static let trailing: CGFloat = 10
    /// Where a top-level row's title starts: the worker rows indent their icon to it.
    static var titleInset: CGFloat { lead + icon + gap }

    /// Selected is the plain grey of a Mac sidebar, so the row keeps its own colors; hovering is lighter.
    static func fill(selected: Bool, hovering: Bool) -> Color {
        if selected { return Color(.systemFill) }
        return hovering ? Color(.quaternarySystemFill) : .clear
    }
}

/// A section's title in the chat list, which folds the section. On the Mac the chevron shows on
/// hover (or while folded), as in Finder's sidebar.
private struct SectionHeader: View {
    let title: String
    let expanded: Bool
    let sidebar: Bool
    let toggle: () -> Void
    @State private var hovering = false

    /// On the Mac the chevron shows while the pointer is over the header, or when it is folded.
    private var showsChevron: Bool {
#if targetEnvironment(macCatalyst)
        hovering || !expanded
#else
        true
#endif
    }

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.ui(size: 17, weight: .bold))
                    .foregroundStyle(Color.ink2)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: ui(14), weight: .semibold))
                    .foregroundStyle(Color.ink2)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .opacity(showsChevron ? 1 : 0)
            }
            .textCase(nil)
            // iPhone drawer: the plain list's own 16.5 pt header margin already reaches the avatars.
            .padding(.leading, sidebar ? Self.sideLeading : -1)
            .padding(.trailing, sidebar ? Self.sideTrailing : 14)
            .padding(.top, 6)
            .padding(.bottom, 2)
            .hitArea(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        .accessibilityAddTraits(.isHeader)
    }

    // The sidebar's header already sits inside its own margin; these put the title's left edge on
    // the rows' avatars (build 208 measured it 8 pt to their right on the iPad).
#if targetEnvironment(macCatalyst)
    private static let sideLeading: CGFloat = -5
    private static let sideTrailing: CGFloat = -9
#else
    private static let sideLeading: CGFloat = -8
    private static let sideTrailing: CGFloat = 0
#endif
}

/// A chat in the sidebar (Mac, iPad) and drawer (iPhone), one line: the bloub (blue dot on its
/// top-right when unread, orange when it waits on you), the title and the time. Hover swaps the
/// right end for the "…" menu.
struct SidebarRow<Items: View>: View {
    @Environment(AppModel.self) private var model
    let session: SessionSummary
    let selected: Bool
    var sidebar = true
    let open: () -> Void
    @ViewBuilder let items: () -> Items
    @State private var hovering = false

    private var unread: Bool { !selected && model.isUnread(session) }

    var body: some View {
        let _ = Perf.count("body.SidebarRow")
        ZStack(alignment: .trailing) {
            Button(action: open) {
                HStack(spacing: 0) {
                    AgentIcon(look: model.look(of: session.id), size: RowMetrics.icon,
                              state: model.agentState(session.id),
                              unread: unread, spinner: true)
                        .padding(.leading, RowMetrics.lead)
                    Text(plain(session.title))
                        .font(.ui(size: 17, weight: unread ? .semibold : .regular))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                        .padding(.leading, RowMetrics.gap)
                    Spacer(minLength: 6)
                }
                .padding(.trailing, RowMetrics.trailing)
                .frame(minHeight: RowMetrics.height)
                .hitArea(.rect)
            }
            .accessibilityValue(session.waitingOnYou ? "Waiting on you" : unread ? "Unread" : "")
#if targetEnvironment(macCatalyst)
            .buttonStyle(.plain)
#else
            .buttonStyle(.borderless)
#endif

            // Sibling of the row Button (never nested inside it) so iPadOS List & Button taps never
            // intercept the menu trigger; kept mounted while hidden so opening the popover does not
            // tear down the Menu if pointer hover leaves the row.
            Menu { items() } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: ui(14), weight: .semibold))
                    .foregroundStyle(Color.ink2)
                    .frame(width: RowMetrics.height - 6, height: RowMetrics.height - 6)
                    .hitArea(.rect)
            }
#if targetEnvironment(macCatalyst)
            .modifier(QuietMenu())
#else
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .hoverEffect(.highlight)
#endif
            .opacity(hovering ? 1 : 0)
            .allowsHitTesting(hovering)
            .accessibilityLabel("More")
            .padding(.trailing, 2)
        }
        .background(RowMetrics.fill(selected: selected, hovering: hovering), in: .rect(cornerRadius: RowMetrics.radius))
        .onHover { hovering = $0 }
        .onChange(of: selected ? (session.unreadAt ?? session.effectiveSortAt) : nil, initial: true) { _, _ in
            if selected, NotificationManager.shared.isAppActive {
                model.markRead(session.id)
            }
        }
    }
}
