import SwiftUI

// iPad and Mac: a swarm's members live in a pane beside the conversation, the way a project's
// threads sit beside its chat. The pane lists the members (or the board); picking one opens its
// own conversation in the pane, and the back button returns to the list.

/// The detail column: the conversation, and beside it the pane when the conversation is a swarm's.
/// When the window is too narrow for both, the pane slides over the conversation instead.
struct SplitDetail<Content: View>: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    /// Only the top of the stack shows the pane, so the pane's one web view has one home.
    var active = true
    @ViewBuilder var content: Content

    /// The pane's width while its edge is being dragged; committed to `nav.paneWidth` on release.
    @State private var dragging: CGFloat?
    @State private var hoverEdge = false

    init(active: Bool = true, @ViewBuilder content: () -> Content) {
        self.active = active
        self.content = content()
    }

    var body: some View {
        GeometryReader { geo in
            let swarm = nav.current.flatMap { model.swarm(for: $0) }
            let visible = active && nav.split && swarm != nil && nav.showPane
            // One width for the list, the board and a member's chat, set by dragging the pane's
            // edge. Below 760 pt the conversation would be too cramped beside it, so the pane
            // slides over instead.
            let over = geo.size.width < 760
            let width = Nav.clampPane(dragging ?? nav.paneWidth, in: geo.size.width)
            ZStack(alignment: .trailing) {
                HStack(spacing: 0) {
                    content.frame(maxWidth: .infinity)
                    if visible, !over, let swarm {
                        Divider().ignoresSafeArea()
                            .overlay { resizeHandle(width: width, total: geo.size.width) }
                            .zIndex(1)
                        SwarmPane(swarm: swarm)
                            .frame(width: width)
                            .transition(.move(edge: .trailing))
                    }
                }
                if visible, over, let swarm {
                    Color.black.opacity(0.12)
                        .ignoresSafeArea()
                        .onTapGesture { nav.togglePane() }
                        .transition(.opacity)
                    SwarmPane(swarm: swarm)
                        .frame(width: min(width, geo.size.width * 0.88))
                        .background(Color.paper.ignoresSafeArea())
                        .compositingGroup()
                        .shadow(color: .black.opacity(0.18), radius: 24)
                        .transition(.move(edge: .trailing))
                }
            }
        }
    }

    /// A strip a few points wide over the divider: drag it to resize the pane.
    private func resizeHandle(width: CGFloat, total: CGFloat) -> some View {
        Rectangle()
            .fill(Color.primary.opacity(hoverEdge || dragging != nil ? 0.2 : 0))
            .frame(width: 3)
            .frame(width: 10)
            .contentShape(.rect)
            .onHover { inside in
                hoverEdge = inside
                if dragging == nil { ResizeCursor.set(inside) }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { g in
                        if dragging == nil { ResizeCursor.set(true) }
                        dragging = Nav.clampPane(nav.paneWidth - g.translation.width, in: total)
                    }
                    .onEnded { _ in
                        if let dragging { nav.paneWidth = dragging }
                        dragging = nil
                        ResizeCursor.set(hoverEdge)
                    }
            )
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }
}

/// The Mac's left-right resize pointer over the pane's edge. UIKit has no such pointer shape,
/// so on Mac Catalyst this reaches AppKit's `NSCursor` by name; elsewhere it does nothing.
@MainActor
enum ResizeCursor {
    static func set(_ resize: Bool) {
#if targetEnvironment(macCatalyst)
        guard let cls = NSClassFromString("NSCursor") as? NSObject.Type else { return }
        let name = resize ? "resizeLeftRightCursor" : "arrowCursor"
        guard let cursor = cls.perform(NSSelectorFromString(name))?.takeUnretainedValue() as? NSObject else { return }
        cursor.perform(NSSelectorFromString("set"))
#endif
    }
}

struct SwarmPane: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    let swarm: SwarmDetail

    var body: some View {
        Group {
            if let id = nav.paneMember {
                MemberPane(swarm: swarm, conversation: id)
            } else {
                MembersView(swarmID: swarm.id, current: nav.current ?? "", embedded: true) { member in
                    if let conv = member.conversation { nav.showMember(conv) }
                }
            }
        }
        .background(Color.paper.ignoresSafeArea())
    }
}

/// One member's own conversation in the pane: who it is, then its chat.
private struct MemberPane: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    let swarm: SwarmDetail
    let conversation: String

    private var member: Member? { swarm.members.first { $0.conversation == conversation } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { withAnimation(.snappy(duration: 0.25)) { nav.pane = .members } } label: { RoundIcon(symbol: "arrow_back") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Members")
                StateGlyph(member: member?.state ?? "waiting", name: member?.name ?? "")
                VStack(alignment: .leading, spacing: 1) {
                    Text(member?.name ?? model.summary(conversation)?.title ?? "")
                        .font(.ui(size: 16, weight: .semibold)).lineLimit(1)
                    if let line = member.flatMap(activity) {
                        Text(plain(line)).font(.ui(size: 13)).foregroundStyle(Color.ink2).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Button { nav.promote() } label: { RoundIcon(symbol: "open_in_new") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open in Main Column")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            Divider()
            ChatView(sessionID: conversation, path: Binding(get: { [] }, set: { routes in
                if case .session(let id)? = routes.last { nav.showMember(id) }
            }), sharedHost: nav.paneHost, inPane: true)
        }
        .task(id: swarm.id) {
            if swarm.board.isEmpty { await model.ensureSwarm(swarm.id) }
        }
    }

    private func activity(_ m: Member) -> String? {
        if m.state == "working", let a = m.activity { return a }
        if let post = m.lastPost { return "#\(post.seq) " + post.text.replacingOccurrences(of: "\n", with: " ") }
        return m.activity
    }
}
