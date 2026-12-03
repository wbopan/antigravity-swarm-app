import SwiftUI

/// iPhone full-width right drawer: a push stack of pages over the Overview (`Nav.phoneStack`).
/// A page opened from the drawer slides in from the right over the one below it; Back or a swipe
/// from the left edge (driven by `RootView`'s drawer gesture through `Nav.phonePop`) slides it off
/// again. Only the top page and the one under it are on screen.
struct MembersView: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    let swarmID: String?
    let scopeID: String
    let current: String
    let open: (Member) -> Void

    static let topBarHorizontalPad: CGFloat = 16
    static let topBarTopPad: CGFloat = 0
    static let topBarBottomPad: CGFloat = 6
    static var topBarHeight: CGFloat { PaneSafariBar.circleSize + topBarTopPad + topBarBottomPad }

    @State private var boardScrollTop = 0

    private var swarm: SwarmDetail? {
        swarmID.flatMap { model.swarms[$0] }
    }

    /// The stack as drawn: the Overview at the bottom (unless the pages were opened over the
    /// chat), then the pushed pages; only the top two are kept on screen.
    private var layers: [Nav.Pane] {
        let all = (nav.phoneStackOverChat ? [] : [Nav.Pane.members]) + nav.phoneStack
        return Array((all.isEmpty ? [.members] : all).suffix(2))
    }

    var body: some View {
        let _ = Perf.count("body.MembersView")
        GeometryReader { geo in
            let width = geo.size.width
            let layers = self.layers
            let top = layers.last ?? .members
            let pop = nav.phonePop
            ZStack(alignment: .top) {
                ForEach(Array(layers.enumerated()), id: \.element) { index, page in
                    let isTop = index == layers.count - 1
                    let stacked = layers.count > 1
                    layer(page, top: top, isTop: isTop)
                        .frame(width: width, height: geo.size.height)
                        .background(Color.paper.ignoresSafeArea())
                        .overlay {
                            if stacked, !isTop {
                                Color.black.opacity(0.08 * (1 - pop))
                                    .ignoresSafeArea()
                                    .allowsHitTesting(false)
                            }
                        }
                        // A shade along the page's left edge while it slides (not `.shadow`, which
                        // renders the subtree as one effect layer and leaves a web view in it blank).
                        .overlay(alignment: .leading) {
                            if stacked, isTop, pop > 0 {
                                LinearGradient(colors: [.black.opacity(0), .black.opacity(0.12)],
                                               startPoint: .trailing, endPoint: .leading)
                                    .frame(width: 14)
                                    .offset(x: -14)
                                    .ignoresSafeArea()
                                    .allowsHitTesting(false)
                            }
                        }
                        .offset(x: stacked ? (isTop ? width * pop : -width * 0.3 * (1 - pop)) : 0)
                        .allowsHitTesting(isTop && pop == 0)
                        .accessibilityHidden(!isTop)
                        .zIndex(Double(index))
                }
            }
            .frame(width: width, height: geo.size.height, alignment: .top)
            .clipped()
        }
        .background(Color.paper.ignoresSafeArea())
        .onChange(of: scopeID) { _, _ in
            if nav.pane != .members { nav.resetPhonePane(afterSlide: true) }
        }
    }

    @ViewBuilder
    private func layer(_ page: Nav.Pane, top: Nav.Pane, isTop: Bool) -> some View {
        switch page {
        case .members:
            PaneOverviewView(
                swarm: swarm,
                scopeID: scopeID,
                current: current,
                topPadding: Self.topBarHeight + 4,
                onOpenBoard: { nav.pane = .board },
                onOpenMember: open
            )
            .overlay(alignment: .top) {
                topBar(overview: true) { PaneTitle(text: "Overview") }
            }
            .overlay(alignment: .bottom) { bottomHomeIndicatorFade }
        case .board:
            if let swarm {
                BoardPane(
                    swarm: swarm,
                    scopeID: scopeID,
                    topPadding: Self.topBarHeight + 6,
                    scrollTopTrigger: boardScrollTop
                )
                .overlay(alignment: .top) { topBar { PaneBoardCapsule { boardScrollTop += 1 } } }
                .overlay(alignment: .bottom) { bottomHomeIndicatorFade }
            } else {
                Color.paper
            }
        case .member(let id):
            // Two worker pages share the drawer's one worker web view: the one underneath is blank.
            if !isTop, case .member = top {
                Color.paper
            } else {
                PhoneMemberPane(swarm: swarm, conversation: id)
                    .overlay(alignment: .top) { topBar { workerCapsule(conversationID: id) } }
            }
        case .web(let id):
            if let tab = nav.webTabs[id] {
                PhoneWebPage(tab: tab, scopeID: scopeID)
            } else {
                Color.paper
            }
        case .artifact(let relPath):
            PhoneArtifactPage(sessionID: nav.artifactSessionID ?? scopeID, relPath: relPath, scopeID: scopeID)
        case .file(let ref):
            PhoneFilePage(ref: ref, scopeID: scopeID)
        case .reel:
            if let swarm {
                PhoneReelPage(swarm: swarm, scopeID: scopeID)
            } else {
                Color.paper
            }
        }
    }

    /// What Back on a page reveals: the page under it, the Overview, or the chat.
    private var backLabel: String {
        guard nav.phonePopsInDrawer else { return "Back to Chat" }
        return nav.phoneStack.count >= 2 ? "Back" : "Back to Overview"
    }

    private func topBar<Center: View>(overview isOverview: Bool = false, @ViewBuilder center: () -> Center) -> some View {
        ZStack {
            HStack(spacing: 8) {
                Button {
                    if isOverview { nav.close() } else { nav.phoneBack() }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: PaneSafariBar.iconSize, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: PaneSafariBar.circleSize, height: PaneSafariBar.circleSize)
                        .glassControl(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isOverview ? "Back to Chat" : backLabel)

                Spacer(minLength: 0)

                if isOverview {
                    PaneOverviewAddMenu(scopeID: scopeID, titlebarInteractive: false)
                }

                PaneSidebarToggle(darkSurface: false)
            }

            center()
                .padding(.horizontal, isOverview ? (PaneSafariBar.circleSize * 2 + 20) : (PaneSafariBar.circleSize + 12))
        }
        .padding(.horizontal, Self.topBarHorizontalPad)
        .padding(.top, Self.topBarTopPad)
        .padding(.bottom, Self.topBarBottomPad)
        .frame(height: Self.topBarHeight)
    }

    private func workerCapsule(conversationID id: String) -> some View {
        let member = swarm?.members.first(where: { $0.conversation == id })
            ?? model.member(for: id)?.member
        let name = member?.label ?? model.summary(id).map { plain($0.title) } ?? "Agent"
        return ChatHeader(
            title: name, id: id, height: PaneSafariBar.circleSize, fontSize: 15,
            titlebarInteractive: false
        )
    }

    private var bottomHomeIndicatorFade: some View {
        LinearGradient(
            colors: [Color.paper.opacity(0), Color.paper.opacity(0.9), Color.paper],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: 34)
        .allowsHitTesting(false)
        .ignoresSafeArea(.container, edges: .bottom)
    }
}

/// Compact iPhone in-place worker conversation hosted on `nav.paneHost` (strictly isolated from
/// `nav.rootHost`) scrolling cleanly underneath `MembersView.topBar`.
private struct PhoneMemberPane: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    let swarm: SwarmDetail?
    let conversation: String

    private func applyInsets() {
        nav.paneHost.minTopClearance = 0
        nav.paneHost.topInset = Double(MembersView.topBarHeight + 6)
    }

    var body: some View {
        ChatView(
            sessionID: conversation,
            sharedHost: nav.paneHost,
            inPane: true
        )
        .onAppear { applyInsets() }
        .onChange(of: conversation) { _, _ in applyInsets() }
        .task(id: swarm?.id ?? conversation) {
            if let swarm, swarm.board.isEmpty {
                await model.ensureSwarm(swarm.id)
            }
        }
    }
}
