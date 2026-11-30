import SwiftUI
import UIKit

/// The swarm map at the top of the Overview's swarm card: who works with whom as blobs joined by
/// bridges, lit while a pair is still talking. Drawn by WebKit (`Web/board.js`, the map view) straight
/// on the card; a fixed 300 pt high strip as wide as the pane, scrolling sideways when the members
/// need more room. A tap on a member sets `selected` (the card then shows that member under the map
/// in place of the plan); a tap on it again or on empty space clears it. The corner button opens the
/// Board.
struct SwarmMapCard: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    @Environment(\.colorScheme) private var colorScheme

    let swarm: SwarmDetail
    let scopeID: String
    @Binding var selected: String?
    let onOpenBoard: () -> Void

    @State private var host = MapWebHost()

    private var themeName: String { colorScheme == .dark ? "dark" : "light" }

    private var coordinator: [String: Any] {
        let summary = model.summary(swarm.id)
        let look = summary.map(Looks.session) ?? Look(hex: IconPalette.auto[0])
        return [
            "name": "coordinator",
            "conversation": swarm.id,
            "shape": look.shape,
            "face": look.face,
            "color": look.hex,
            "pose": (model.agentState(swarm.id) ?? .idle).wire.pose,
            "state": (model.agentState(swarm.id) ?? .idle).wire.state,
        ]
    }

    /// What the map shows; a change sends it again.
    private var signature: String {
        let members = swarm.members.map { m in
            "\(m.name):\(m.label):\(model.agentState(m).wire):\(m.shape ?? ""):\(m.face ?? ""):\(m.color ?? m.autoColor ?? ""):\(m.recent?.last?.ts ?? 0):\(m.recent?.last?.running == true):\(m.activity ?? "")"
        }.joined(separator: ",")
        let last = swarm.board.last
        return "\(swarm.id)|\(swarm.board.count)|\(last?.seq ?? -1)|\(members)|\(String(describing: model.agentState(swarm.id)))|\(themeName)"
    }

    var body: some View {
        ChatWebView(host: host.inner)
            .frame(maxWidth: .infinity)
            .frame(height: 300)
            .overlay(alignment: .topTrailing) {
                Button {
                    guard !nav.isIgnoringDrawerTap else { return }
                    onOpenBoard()
                } label: {
                    Image(systemName: "list.bullet.rectangle")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: 32, height: 32)
                        .glassControl(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Board")
                // Centred `Corner.card` from the card's edges: concentric with its corner.
                .padding(Corner.card - 16)
            }
            .onAppear {
                bind()
                let scroll = host.inner.webView.scrollView
                scroll.isScrollEnabled = true
                scroll.alwaysBounceVertical = false
                scroll.showsVerticalScrollIndicator = false
                host.inner.setTheme(themeName)
                push()
                host.inner.mapSelect(selected)
            }
            .onChange(of: signature) { _, _ in push() }
            .onChange(of: colorScheme) { _, _ in host.inner.setTheme(themeName) }
            .onChange(of: selected) { _, name in host.inner.mapSelect(name) }
    }

    private func push() {
        host.inner.setBoard(swarm: swarm, coordinator: coordinator, states: model.agentState, theme: themeName)
    }

    private func bind() {
        host.inner.apiProvider = { [model] in model.api }
        host.inner.onAction = { action in
            switch action {
            case .openMember(let sid):
                nav.openMember(sid)
            case .openSwarmPane:
                onOpenBoard()
            case .mapSelect(let name):
                selected = name
            default:
                break
            }
        }
    }
}
