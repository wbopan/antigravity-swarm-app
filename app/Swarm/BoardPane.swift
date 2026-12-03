import SwiftUI
import UIKit

/// The Board subpage (Mac/iPad right pane and the iPhone drawer): every board post by day, drawn by
/// WebKit (`Web/board.js`, the board view) like the transcript. The map is in the Overview.
struct BoardPane: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    @Environment(\.colorScheme) private var colorScheme

    let swarm: SwarmDetail
    let scopeID: String
    var topPadding: CGFloat = 0
    /// When > 0 (a pane that ignores the top safe area), the total top clearance; see `ChatWebHost`.
    var minTopClearance: CGFloat = 0
    var scrollTopTrigger: Int = 0

    @State private var hostOwnerID = UUID()
    @State private var previewImages: PreviewRequest?

    private var host: BoardWebHost { nav.boardHost }

    private var themeName: String { colorScheme == .dark ? "dark" : "light" }

    private var coordinator: [String: Any] {
        let summary = model.summary(swarm.id)
        let look = model.look(of: swarm.id)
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

    /// What the page shows; a change sends the board again (new posts go as an append).
    private var signature: String {
        let members = swarm.members.map { "\($0.name):\(model.agentState($0).wire):\($0.shape ?? ""):\($0.face ?? ""):\($0.color ?? "")" }.joined(separator: ",")
        let last = swarm.board.last
        return "\(swarm.id)|\(swarm.board.count)|\(last?.seq ?? -1)|\(last?.text.count ?? 0)|\(members)|\(swarm.frames?.count ?? 0)|\(swarm.channels?.count ?? 0)|\(String(describing: model.agentState(swarm.id)))|\(themeName)"
    }

    var body: some View {
        let _ = Perf.count("body.BoardPane")
        ChatWebView(host: host.inner)
            .background(Color.paper)
            .overlay {
                if swarm.board.isEmpty && swarm.members.isEmpty {
                    ContentUnavailableView("No Posts", systemImage: "bubble.left.and.bubble.right")
                }
            }
            .sheet(item: $previewImages) { req in
                MediaPreviewSheet(urls: req.urls, initialIndex: req.index)
                    .environment(model)
                    .sheetSize()
            }
            .onAppear {
                host.inner.claimOwner(hostOwnerID)
                // Names and marks of agents outside this swarm, for the chips (`/v1/agent-labels`).
                host.inner.mentionProvider = Mentions.provider(model)
                bind()
                applyInsets()
                host.inner.setTheme(themeName)
                push()
                consumeNav()
                nav.syncPaneHostVisibility()
            }
            .onDisappear {
                nav.loadedBoardHost?.inner.releaseOwner(hostOwnerID, hide: true)
            }
            .onChange(of: signature) { _, _ in push() }
            .onChange(of: colorScheme) { _, _ in host.inner.setTheme(themeName) }
            .onChange(of: topPadding) { _, _ in applyInsets() }
            .onChange(of: minTopClearance) { _, _ in applyInsets() }
            .onChange(of: scrollTopTrigger) { _, _ in host.inner.boardScrollTop() }
            .onChange(of: nav.highlightBoardSeq) { _, _ in consumeNav() }
            .onChange(of: nav.selectedBoardChannel) { _, _ in consumeNav() }
            .task(id: swarm.id) {
                // A session page brings only the newest posts (seqs start at 1); the pane shows all.
                if swarm.board.isEmpty || (swarm.board.first?.seq ?? 1) > 1 { await model.ensureSwarm(swarm.id) }
            }
    }

    private func push() {
        host.inner.setBoard(swarm: swarm, looks: model.looks(of: swarm), coordinator: coordinator, states: model.agentState, theme: themeName)
    }

    private func consumeNav() {
        if let ch = nav.selectedBoardChannel {
            nav.selectedBoardChannel = nil
            host.inner.boardChannel(ch)
        }
        if let seq = nav.highlightBoardSeq {
            nav.highlightBoardSeq = nil
            host.inner.boardJump(seq: seq)
        }
    }

    private func applyInsets() {
        host.inner.minTopClearance = Double(minTopClearance)
        host.inner.topInset = minTopClearance > 0 ? 0 : Double(topPadding)
    }

    private func bind() {
        host.inner.apiProvider = { [model] in model.api }
        host.inner.onAction = { action in
            switch action {
            case .openMember(let sid):
                nav.openMember(sid)
            case .openLink(let url):
                nav.openWeb(url, in: scopeID)
            case .openReel(let frameId, _):
                nav.openReel(frameID: frameId)
            case .previewImage(let urls, let index):
                previewImages = PreviewRequest(urls: urls, index: index)
            case .openArtifact(let sid, let path, _):
                nav.openArtifact(path, in: sid?.isEmpty == false ? sid! : swarm.id)
            case .openSwarmPane(_, let seq, let channel):
                if let channel { host.inner.boardChannel(channel) }
                if let seq { host.inner.boardJump(seq: seq) }
            case .copyText(let text):
                UIPasteboard.general.string = text
            case .openFileLink(let path, let lineStart, let lineEnd, _):
                nav.openFile(FileRef(path: path, lineStart: lineStart, lineEnd: lineEnd), in: scopeID)
            default:
                break
            }
        }
    }
}
