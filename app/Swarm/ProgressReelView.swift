import SwiftUI
import UIKit

// Shared authenticated async image loader (backed by `ChatMediaCache`) plus Level 2
// Progress Reel subpage with native SwiftUI Before/After wipe comparison, filmstrip
// scrubber, Board #seq jump, and iPhone `PhoneReelPage`.

// MARK: - Authenticated Swarm Image View

struct SwarmAsyncImage: View {
    @Environment(AppModel.self) private var model
    let path: String
    var contentMode: ContentMode = .fit

    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .transition(.arrive)
            } else if failed {
                Image(systemName: "photo")
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(Color.ink2)
            } else {
                WaitSpinner(small: true)
            }
        }
        .animation(Motion.arrive, value: image != nil)
        .task(id: path) {
            await load()
        }
    }

    private func load() async {
        failed = false
        guard let data = await ChatMediaCache.shared.loadImageData(for: path, api: model.api) else {
            failed = true
            return
        }
        let decoded = await Task.detached(priority: .userInitiated) {
            UIImage(data: data)?.preparingForDisplay()
        }.value
        if let decoded {
            image = decoded
        } else {
            failed = true
        }
    }
}

// MARK: - Shared Progress Reel State

@Observable @MainActor
final class ReelState {
    var selectedIndex: Int = 0
    var compareMode: Bool = false
    var compareIndex: Int = 0
    var splitRatio: CGFloat = 0.5

    func sync(frames: [SwarmFrame], requestedID: String?) {
        guard !frames.isEmpty else {
            selectedIndex = 0
            compareIndex = 0
            compareMode = false
            return
        }
        if let requestedID, let idx = frames.firstIndex(where: { $0.id == requestedID }) {
            selectedIndex = idx
        } else if selectedIndex >= frames.count {
            selectedIndex = frames.count - 1
        }
        if frames.count < 2 {
            compareMode = false
            compareIndex = 0
        } else if compareIndex >= frames.count || compareIndex == selectedIndex {
            compareIndex = max(0, selectedIndex > 0 ? selectedIndex - 1 : 1)
        }
    }

    func toggleCompare(frameCount: Int) {
        guard frameCount >= 2 else { return }
        compareMode.toggle()
        if compareMode {
            compareIndex = selectedIndex > 0 ? selectedIndex - 1 : 0
            if selectedIndex == compareIndex, frameCount > 1 {
                selectedIndex = min(frameCount - 1, compareIndex + 1)
            }
            splitRatio = 0.5
        }
    }
}

// MARK: - Centered Glass Progress Reel Capsule

struct ProgressReelCapsule: View {
    let framesCount: Int
    @Bindable var state: ReelState
    let height: CGFloat
    let fontSize: CGFloat

    private var miniSize: CGFloat { height >= 36 ? 26 : 24 }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "photo.stack")
                .font(.system(size: fontSize, weight: .medium))
                .foregroundStyle(Color.accentColor)
            Text("Progress Reel")
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            if framesCount > 0 {
                Text("\(min(state.selectedIndex + 1, framesCount))/\(framesCount)")
                    .font(.system(size: fontSize - 2, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Color.ink2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.07), in: .capsule)
            }
            if framesCount >= 2 {
                Button {
                    withAnimation(Motion.standard) {
                        state.toggleCompare(frameCount: framesCount)
                    }
                } label: {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.system(size: fontSize - 1, weight: .medium))
                        .foregroundStyle(state.compareMode ? Color.white : Color.ink2)
                        .frame(width: miniSize, height: miniSize)
                        .background(
                            state.compareMode ? Color.accentColor : Color.primary.opacity(0.07),
                            in: .circle
                        )
                        .hitArea(.circle)
                }
                .buttonStyle(.plain)
                .macBarAction(help: state.compareMode ? "Single View" : "Compare View") {
                    withAnimation(Motion.standard) {
                        state.toggleCompare(frameCount: framesCount)
                    }
                }
                .help(state.compareMode ? "Single View" : "Compare View")
                .accessibilityLabel(state.compareMode ? "Single View" : "Compare View")
            }
        }
        .padding(.leading, 13)
        .padding(.trailing, framesCount >= 2 ? 6 : 13)
        .frame(height: height)
        .glassControl(.capsule)
    }
}

// MARK: - Progress Reel Content View

struct ProgressReelView: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav

    let swarm: SwarmDetail
    @Bindable var state: ReelState
    var topPadding: CGFloat = 0
    var onJumpBoard: (Int) -> Void

    @State private var previewImages: PreviewRequest?

    private var frames: [SwarmFrame] { swarm.frames ?? [] }

    private var currentFrame: SwarmFrame? {
        guard frames.indices.contains(state.selectedIndex) else { return nil }
        return frames[state.selectedIndex]
    }

    private var beforeFrame: SwarmFrame? {
        guard frames.indices.contains(state.compareIndex) else { return nil }
        return frames[state.compareIndex]
    }

    var body: some View {
        VStack(spacing: 0) {
            if frames.isEmpty {
                Spacer(minLength: 0)
                ContentUnavailableView("No Screenshots", systemImage: "photo.stack")
                Spacer(minLength: 0)
            } else {
                stage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, topPadding + 6)
                    .padding(.horizontal, 14)

                bottomDock
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 12)
            }
        }
        .background(Color.paper)
        .sheet(item: $previewImages) { req in
            MediaPreviewSheet(urls: req.urls, initialIndex: req.index)
                .environment(model)
                .sheetSize()
        }
        .onAppear {
            state.sync(frames: frames, requestedID: nav.selectedReelFrameID)
            nav.selectedReelFrameID = nil
        }
        .onChange(of: frames.map(\.id)) { _, _ in
            state.sync(frames: frames, requestedID: nav.selectedReelFrameID)
            nav.selectedReelFrameID = nil
        }
        .onChange(of: nav.selectedReelFrameID) { _, requested in
            guard requested != nil else { return }
            state.sync(frames: frames, requestedID: requested)
            nav.selectedReelFrameID = nil
        }
    }

    @ViewBuilder
    private var stage: some View {
        if state.compareMode, let before = beforeFrame, let after = currentFrame {
            VStack(spacing: 8) {
                CompareWipeStage(
                    beforeURL: before.url,
                    afterURL: after.url,
                    beforeLabel: "Before #\(state.compareIndex + 1)",
                    afterLabel: "After #\(state.selectedIndex + 1)",
                    splitRatio: $state.splitRatio
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(.rect(cornerRadius: Corner.card))
                .overlay(
                    RoundedRectangle(cornerRadius: Corner.card)
                        .strokeBorder(Color.line.opacity(0.55), lineWidth: 0.5)
                )

                captionRow(after)
            }
        } else if let frame = currentFrame {
            VStack(spacing: 8) {
                ZStack {
                    Color.bubble.opacity(0.5)
                    SwarmAsyncImage(path: frame.url, contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .clipShape(.rect(cornerRadius: Corner.card))
                .overlay(
                    RoundedRectangle(cornerRadius: Corner.card)
                        .strokeBorder(Color.line.opacity(0.55), lineWidth: 0.5)
                )
                .onTapGesture {
                    let urls = frames.map { ChatWebHost.rewriteMediaURL($0.url) }
                    previewImages = PreviewRequest(urls: urls, index: state.selectedIndex)
                }

                captionRow(frame)
            }
        }
    }

    private func captionRow(_ frame: SwarmFrame) -> some View {
        HStack(spacing: 8) {
            if let agent = frame.agent, !agent.isEmpty {
                Text(agent)
                    .font(.ui(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            if let caption = frame.caption, !caption.isEmpty {
                Text(caption)
                    .font(.ui(size: 13))
                    .foregroundStyle(Color.ink2)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 6)
            if let seq = frame.seq {
                Button {
                    onJumpBoard(seq)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "bubble.left.and.bubble.right")
                            .font(.system(size: ui(11.5), weight: .medium))
                        Text("#\(seq)")
                            .font(.ui(size: 12.5, weight: .semibold, design: .monospaced))
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.accentSoft, in: .capsule)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 2)
    }

    private var bottomDock: some View {
        VStack(spacing: 8) {
            if frames.count > 1 {
                Slider(
                    value: Binding(
                        get: { Double(state.selectedIndex) },
                        set: { next in
                            let idx = max(0, min(frames.count - 1, Int(next.rounded())))
                            if state.selectedIndex != idx {
                                state.selectedIndex = idx
                                if state.compareMode, state.compareIndex == idx {
                                    state.compareIndex = idx > 0 ? idx - 1 : min(frames.count - 1, 1)
                                }
                            }
                        }
                    ),
                    in: 0...Double(frames.count - 1),
                    step: 1
                )
                .tint(Color.accentColor)
            }

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(frames.enumerated()), id: \.element.id) { idx, frame in
                            let isSelected = idx == state.selectedIndex
                            let isBefore = state.compareMode && idx == state.compareIndex
                            Button {
                                withAnimation(Motion.standard) {
                                    if state.compareMode && idx != state.selectedIndex {
                                        if idx < state.selectedIndex {
                                            state.compareIndex = idx
                                        } else {
                                            state.compareIndex = state.selectedIndex
                                            state.selectedIndex = idx
                                        }
                                    } else {
                                        state.selectedIndex = idx
                                    }
                                }
                            } label: {
                                ZStack(alignment: .bottomTrailing) {
                                    SwarmAsyncImage(path: frame.thumbUrl ?? frame.url, contentMode: .fill)
                                        .frame(width: 64, height: 44)
                                        .background(Color.bubble)
                                        .clipShape(.rect(cornerRadius: Corner.tile))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: Corner.tile)
                                                .strokeBorder(
                                                    isSelected ? Color.accentColor : (isBefore ? Color.orange : Color.line.opacity(0.6)),
                                                    lineWidth: (isSelected || isBefore) ? 2 : 0.5
                                                )
                                        )
                                }
                            }
                            .buttonStyle(.plain)
                            .id(frame.id)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .onChange(of: state.selectedIndex) { _, idx in
                    if frames.indices.contains(idx) {
                        withAnimation(Motion.standard) {
                            proxy.scrollTo(frames[idx].id, anchor: .center)
                        }
                    }
                }
            }
        }
        // Thumbnails are 10 at a 12 pt inset: concentric with the card's corner.
        .padding(12)
        .background(Color.bubble.opacity(0.8), in: .rect(cornerRadius: Corner.card))
        .overlay(
            RoundedRectangle(cornerRadius: Corner.card)
                .strokeBorder(Color.line.opacity(0.5), lineWidth: 0.5)
        )
    }
}

// MARK: - Before/After Wipe Compare Stage

private struct CompareWipeStage: View {
    let beforeURL: String
    let afterURL: String
    let beforeLabel: String
    let afterLabel: String
    @Binding var splitRatio: CGFloat

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let h = max(1, geo.size.height)
            let dividerX = max(16, min(w - 16, w * splitRatio))

            ZStack {
                Color.bubble.opacity(0.5)

                // Full "After" layer underneath
                SwarmAsyncImage(path: afterURL, contentMode: .fit)
                    .frame(width: w, height: h)

                // Clipped "Before" layer on the leading side
                SwarmAsyncImage(path: beforeURL, contentMode: .fit)
                    .frame(width: w, height: h)
                    .clipShape(HorizontalClipRect(width: dividerX))

                // Divider line & draggable circular handle
                Rectangle()
                    .fill(Color.white.opacity(0.92))
                    .frame(width: 2, height: h)
                    .shadow(color: .black.opacity(0.3), radius: 2)
                    .position(x: dividerX, y: h / 2)

                Circle()
                    .fill(Color.paper.opacity(0.92))
                    .frame(width: 30, height: 30)
                    .overlay {
                        Image(systemName: "arrow.left.and.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary)
                    }
                    .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
                    .position(x: dividerX, y: h / 2)

                // Restrained corner pills
                VStack {
                    HStack {
                        labelChip(beforeLabel)
                        Spacer(minLength: 0)
                        labelChip(afterLabel)
                    }
                    .padding(10)
                    Spacer(minLength: 0)
                }
            }
            .hitArea(.rect)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        splitRatio = max(0.05, min(0.95, value.location.x / w))
                    }
            )
        }
    }

    private func labelChip(_ title: String) -> some View {
        Text(title)
            .font(.ui(size: 11.5, weight: .semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .glassEffect(.regular, in: .capsule) // design-lint: allow (a label over the image, not a control)
    }
}

private struct HorizontalClipRect: Shape {
    var width: CGFloat

    var animatableData: CGFloat {
        get { width }
        set { width = newValue }
    }

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY, width: max(0, min(rect.width, width)), height: rect.height))
    }
}

// MARK: - iPhone drawer progress reel page

struct PhoneReelPage: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    let swarm: SwarmDetail
    let scopeID: String?

    @State private var state = ReelState()

    private var frames: [SwarmFrame] { swarm.frames ?? [] }

    var body: some View {
        ZStack(alignment: .top) {
            ProgressReelView(
                swarm: swarm,
                state: state,
                topPadding: PaneSafariBar.barHeight + 4,
                onJumpBoard: { seq in
                    nav.openBoard(seq: seq)
                }
            )

            HStack(spacing: 8) {
                Button {
                    nav.phoneBack()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: PaneSafariBar.iconSize, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: PaneSafariBar.circleSize, height: PaneSafariBar.circleSize)
                        .glassControl(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back")

                Spacer(minLength: 0)

                ProgressReelCapsule(
                    framesCount: frames.count,
                    state: state,
                    height: PaneSafariBar.circleSize,
                    fontSize: 15
                )

                Spacer(minLength: 0)

                Menu {
                    if frames.count >= 2 {
                        Button {
                            state.toggleCompare(frameCount: frames.count)
                        } label: {
                            Label(
                                state.compareMode ? "Single View" : "Compare View",
                                systemImage: "rectangle.split.2x1"
                            )
                        }
                    }
                    if frames.indices.contains(state.selectedIndex), let seq = frames[state.selectedIndex].seq {
                        Button {
                            nav.openBoard(seq: seq)
                        } label: {
                            Label("View Board #\(seq)", systemImage: "bubble.left.and.bubble.right")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: PaneSafariBar.iconSize, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: PaneSafariBar.circleSize, height: PaneSafariBar.circleSize)
                        .glassControl(.circle)
                }
                .modifier(QuietMenu())
                .accessibilityLabel("Reel Actions")
            }
            .padding(.horizontal, MembersView.topBarHorizontalPad)
            .padding(.top, MembersView.topBarTopPad)
            .padding(.bottom, MembersView.topBarBottomPad)
        }
        .background(Color.paper)
    }
}
