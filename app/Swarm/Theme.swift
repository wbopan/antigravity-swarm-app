import SwiftUI
import UIKit

/// iOS system colors throughout; the only added color is one flat line color per agent, in the spirit of a transit map.
extension Color {
    static let paper = Color(.systemBackground)
    static let bubble = Color(.secondarySystemBackground)
    static let card = Color(.systemBackground)
    static let line = Color(.separator)
    static let ink2 = Color(.secondaryLabel)
    static let accentSoft = Color.accentColor.opacity(0.14)

    private static let lines: [Color] = [
        Color(red: 0.90, green: 0.20, blue: 0.16), Color(red: 0.00, green: 0.60, blue: 0.83), Color(red: 0.98, green: 0.72, blue: 0.00),
        Color(red: 0.17, green: 0.63, blue: 0.35), Color(red: 0.56, green: 0.37, blue: 0.64), Color(red: 0.93, green: 0.49, blue: 0.06),
        Color(red: 0.93, green: 0.44, blue: 0.65), Color(red: 0.00, green: 0.66, blue: 0.62),
    ]

    private static let lineHex: [String] = [
        "#E63329", "#0099D4", "#FAB800", "#2BA159",
        "#8F5EA3", "#ED7D0F", "#ED70A6", "#00A89E",
    ]

    private static func metroIndex(_ name: String) -> Int {
        Int(name.unicodeScalars.reduce(UInt32(7)) { ($0 &* 31) &+ $1.value } % UInt32(lines.count))
    }

    /// The line color of an agent, stable for its name.
    static func metro(_ name: String) -> Color {
        lines[metroIndex(name)]
    }

    /// CSS hex string matching `metro(_:)`, for the WebView chat surface.
    static func metroHex(_ name: String) -> String {
        lineHex[metroIndex(name)]
    }
}

/// A menu that looks like its label everywhere: on the Mac a menu is otherwise a bordered
/// pull-down button with an arrow.
struct QuietMenu: ViewModifier {
    func body(content: Content) -> some View {
        content.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
    }
}

/// The swarm mark: a honeycomb.
struct SwarmMark: View {
    var size: CGFloat = 22
    var body: some View { Sym("hive", size: size) }
}

/// An icon from the bundled Material Symbols set (Assets.xcassets/Symbols), by its Material name.
/// Antigravity names each tool step's icon this way, so the transcript shows the same glyphs.
struct Sym: View {
    let name: String
    var size: CGFloat = 20

    init(_ name: String, size: CGFloat = 20) {
        self.name = name
        self.size = size
    }

    var body: some View {
        Image(Self.asset(name))
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    @MainActor private static var known: [String: String] = [:]

    @MainActor static func asset(_ name: String) -> String {
        if let hit = known[name] { return hit }
        let path = "Symbols/\(name)"
        let found = UIImage(named: path) != nil ? path : "Symbols/build"
        known[name] = found
        return found
    }
}

/// What a conversation or an agent is doing, as one small station glyph.
struct StateGlyph: View {
    enum Kind { case working, asking, idle, stopped }
    let kind: Kind
    var color: Color = .secondary

    var body: some View {
        Group {
            switch kind {
            case .working:
                ProgressView().controlSize(.small).tint(color)
            case .asking:
                Circle().fill(Color.orange).frame(width: 12, height: 12)
            case .idle:
                Circle().strokeBorder(color, lineWidth: 3).frame(width: 14, height: 14)
            case .stopped:
                Circle().strokeBorder(Color(.tertiaryLabel), lineWidth: 3).frame(width: 14, height: 14)
            }
        }
        .frame(width: 20, height: 20)
    }

    init(_ kind: Kind) { self.kind = kind }

    init(member state: String, name: String) {
        color = Color.metro(name)
        switch state {
        case "working": kind = .working
        case "asking": kind = .asking
        case "waiting": kind = .idle
        default: kind = .stopped
        }
    }

    init(session s: SessionSummary) {
        kind = s.waitingOnYou ? .asking : (s.working ? .working : .idle)
        color = Color(.tertiaryLabel)
    }
}

/// A button icon in the top bar.
struct RoundIcon: View {
    let symbol: String
    var body: some View {
#if targetEnvironment(macCatalyst)
        // The Mac toolbar takes only the image out of a label, at its own size, and drops the
        // frame: hand it an image already drawn at the size of the system's toolbar icons.
        Image(uiImage: Sym.image(symbol, size: 18))
#else
        Sym(symbol, size: 22).frame(width: 30, height: 30)
#endif
    }
}

extension Sym {
    /// A Material symbol drawn at a fixed point size, for places that ignore SwiftUI sizing.
    @MainActor static func image(_ name: String, size: CGFloat) -> UIImage {
        guard let source = UIImage(named: asset(name)) else { return UIImage() }
        let box = CGSize(width: size, height: size)
        return UIGraphicsImageRenderer(size: box).image { _ in source.draw(in: CGRect(origin: .zero, size: box)) }
            .withRenderingMode(.alwaysTemplate)
    }
}

extension View {
    /// A sheet's size on the Mac, where it otherwise opens as a small form window.
    func sheetSize() -> some View {
#if targetEnvironment(macCatalyst)
        frame(minWidth: 640, idealWidth: 720, minHeight: 680, idealHeight: 820)
#else
        self
#endif
    }
}

/// A close button for sheets without a bar of their own: on the Mac a sheet cannot be swiped away.
private struct SheetClose: ViewModifier {
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
#if targetEnvironment(macCatalyst)
        content.overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Sym("close", size: 18).foregroundStyle(Color.ink2)
                    .frame(width: 30, height: 30).background(Color.bubble, in: .circle)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close")
            .padding(14)
        }
#else
        content
#endif
    }
}

extension View {
    func sheetClose() -> some View { modifier(SheetClose()) }
}

extension Font {
    /// The app's type, at the iPhone's sizes. The Mac's system text is about a fifth smaller
    /// (13 pt body against 17), so there every size shrinks to match the other Mac apps.
    static func ui(size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
#if targetEnvironment(macCatalyst)
        .system(size: (size * 0.8).rounded(), weight: weight, design: design)
#else
        .system(size: size, weight: weight, design: design)
#endif
    }
}

/// A size in the iPhone's points, shrunk on the Mac like `Font.ui`, for icons that sit beside text.
func ui(_ size: CGFloat) -> CGFloat {
#if targetEnvironment(macCatalyst)
    (size * 0.8).rounded()
#else
    size
#endif
}

/// A light band that sweeps across text while the step it names is running.
struct Shimmer: ViewModifier {
    @State private var phase: CGFloat = -0.4

    func body(content: Content) -> some View {
        content
            .overlay {
                GeometryReader { g in
                    LinearGradient(colors: [.clear, Color.primary.opacity(0.85), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: max(40, g.size.width * 0.35))
                        .offset(x: phase * g.size.width)
                }
                .mask(content)
                .allowsHitTesting(false)
            }
            .onAppear {
                withAnimation(.linear(duration: 1.6).repeatForever(autoreverses: false)) { phase = 1.1 }
            }
    }
}

extension View {
    func shimmer(_ on: Bool) -> some View {
        Group { if on { modifier(Shimmer()) } else { self } }
    }
}
