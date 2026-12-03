import SwiftUI

/// A conversation's header: one glass capsule in the toolbar's row (the bar's principal item on
/// iPhone and iPad, laid over the titlebar on the Mac) with the name and a chevron
/// (the agent's avatar is in the transcript's live area, by what it is doing). A tap opens the
/// agent's menu (`AgentMenu`), the same one its rows in the chat list and the Overview open. It
/// hugs the name and shrinks (the name truncating) to the width its parent offers; connection
/// trouble shows as a pill above the composer, never in here.
struct ChatHeader: View {
    let title: String
    /// The conversation whose menu the capsule opens.
    let id: String

#if targetEnvironment(macCatalyst)
    static let height: CGFloat = 32
    /// From the top of the capsule to the bottom of the toolbar (the top of the safe area).
    static let lift: CGFloat = 42
    static let sideInset: CGFloat = 64
    private let nameSize: CGFloat = 13
#else
    static let height: CGFloat = 44
    private let nameSize: CGFloat = 15
#endif

    /// The pane's worker capsules pass their bar's sizes; the chat's header uses the defaults.
    var height: CGFloat = Self.height
    var fontSize: CGFloat? = nil
    /// It sits inside the Mac's titlebar band: without this the titlebar takes the click
    /// (window drag) instead of the capsule.
    var titlebarInteractive = true

    var body: some View {
        let _ = Perf.count("body.ChatHeader")
        let size = fontSize ?? nameSize
        Menu {
            AgentMenu(id: id)
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: size, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: size - 2, weight: .semibold))
                    .foregroundStyle(Color.ink2)
            }
            .padding(.leading, 16)
            .padding(.trailing, 12)
            .frame(height: height)
            .glassControl(.capsule)
            .contentShape(.capsule)
        }
        .modifier(QuietMenu())
        .menuOrder(.fixed)
        .macTitlebarInteractive(active: titlebarInteractive)
        .accessibilityLabel(title)
    }
}

/// The soft top edge behind the floating headers (main column and right pane): blur that fades
/// out downwards, under a paper wash that fades faster, so text passing under the header
/// softens instead of running into the capsule. Laid out with its bottom where the effect ends;
/// it reaches up to the window's top edge.
struct TopEdgeBlur: View {
    /// How far below the top of the safe area the effect reaches.
    let depth: CGFloat
    var paper: Color = .paper

    var body: some View {
        Color.clear
            .frame(height: depth)
            .frame(maxWidth: .infinity)
            .background(alignment: .bottom) {
                ZStack {
                    Rectangle().fill(.ultraThinMaterial) // design-lint: allow (top-edge blur, not a control)
                        .mask(LinearGradient(stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: 0.45),
                            .init(color: .clear, location: 1),
                        ], startPoint: .top, endPoint: .bottom))
                    LinearGradient(stops: [
                        .init(color: paper.opacity(0.88), location: 0),
                        .init(color: paper.opacity(0.55), location: 0.55),
                        .init(color: paper.opacity(0), location: 1),
                    ], startPoint: .top, endPoint: .bottom)
                }
                .ignoresSafeArea(.container, edges: .top)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
