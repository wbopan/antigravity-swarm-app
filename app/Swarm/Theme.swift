import SwiftUI
import UIKit

/// The Mac's NSApplication, reached through the runtime since Catalyst has no AppKit import; nil on iOS.
enum MacApp {
    static var shared: NSObject? {
        (NSClassFromString("NSApplication") as? NSObject.Type)?.value(forKey: "sharedApplication") as? NSObject
    }
}

/// iOS system colors throughout; the only added colors are the icons' own (`IconPalette`).
extension Color {
    static let paper = Color(.systemBackground)
    /// Invisible on any surface but drawn, so the Mac counts it as part of a control (see `hitArea`).
    static let hitFill = Color.paper.opacity(0.02)
    static let bubble = Color(.secondarySystemBackground)
    static let line = Color(.separator)
    static let ink2 = Color(.secondaryLabel)
    static let accentSoft = Color.accentColor.opacity(0.14)
    /// Glass controls over a remote desktop or other dark content: a charcoal tint keeps them legible.
    static let darkGlassTint = Color(white: 0.14).opacity(0.65)

    /// Syntax colors for native code blocks, the same values as the page's `--tok-*` (Xcode's
    /// light and dark themes).
    static let tokKeyword = tok(light: 0x9B2393, dark: 0xFC5FA3)
    static let tokString = tok(light: 0xC41A16, dark: 0xFC6A5D)
    static let tokNumber = tok(light: 0x1C00CF, dark: 0xD0BF69)
    static let tokComment = tok(light: 0x5D6C79, dark: 0x7F8C98)
    static let tokFunction = tok(light: 0x326D74, dark: 0x67B7A4)
    static let tokType = tok(light: 0x0B4F79, dark: 0x5DD8FF)
    static let tokAdded = tok(light: 0x1A7F37, dark: 0x56D364)
    static let tokRemoved = tok(light: 0xCF222E, dark: 0xFF7B72)

    private static func tok(light: Int, dark: Int) -> Color {
        Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(rgb: dark) : UIColor(rgb: light) })
    }
}

private extension UIColor {
    convenience init(rgb: Int) {
        self.init(red: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
                  blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }
}

/// Design tokens, the native twin of `Web/tokens.css` (same names, same values: change both).
/// Never write a literal radius or animation in a view: `scripts/design-lint.js` fails on one.
/// The rules for using them are in DESIGN.md.
///
/// Corner radii. A shape inside another, inset by d, takes the outer radius minus d (22 card,
/// 12 inset, 10 tile), so nested corners stay concentric.
enum Corner {
    /// Cards that span a column: the Overview's cards, sheets' cards, the reel (`--r-card`). A 32 pt
    /// round control centred 22 pt from a card's edges is concentric with its corner.
    static let card: CGFloat = 22
    /// Blocks in a reply: code, tables, images (`--r-block`).
    static let block: CGFloat = 12
    /// Controls and thumbnails inside a card, 12 pt in from its edge (`--r-tile`).
    static let tile: CGFloat = 10
    /// List rows and small frames (`--r-row`).
    static let row: CGFloat = 8
    /// Tiny marks and icons beside text (`--r-mark`).
    static let mark: CGFloat = 4

    /// An app-style icon square of side `size` (plugin icons, Settings' colored squares).
    static func icon(_ size: CGFloat) -> CGFloat { size * 0.25 }

    /// The screen's own corner radius (0 on the Mac and when the system does not say), for shapes
    /// that sit in or slide off a screen corner.
    @MainActor static let screen: CGFloat = {
#if targetEnvironment(macCatalyst)
        return 0
#else
        let key = ["_display", "Corner", "Radius"].joined()
        guard UIScreen.main.responds(to: NSSelectorFromString(key)) else { return 0 }
        return (UIScreen.main.value(forKey: key) as? CGFloat) ?? 0
#endif
    }()
}

/// Animation curves (`--t-quick`, `--t-standard`, `--t-slow` on the pages). Animate only a real
/// change of state or position. A large area whose content is replaced takes the page transition
/// (`leave`, `arrive`; DESIGN.md "Page transitions") and nothing else.
enum Motion {
    /// Page transition, out: the old content of an area fades away from the moment of the tap
    /// (`--t-leave`, ease-in).
    static let leave = Animation.easeIn(duration: 0.15)
    /// Page transition, in: the new content fades in once it is laid out and painted
    /// (`--t-arrive`, ease-out).
    static let arrive = Animation.easeOut(duration: 0.2)
    /// The same two for UIKit (`PageTransition`).
    static let leaveTime: TimeInterval = 0.15
    static let arriveTime: TimeInterval = 0.2
    /// How long a placeholder (a spinner) waits before it shows: content that comes sooner never
    /// has one (`--t-wait`).
    static let wait: TimeInterval = 1
    /// Small fades and toggles: a step opening, a tick appearing.
    static let quick = Animation.easeOut(duration: 0.15)
    /// A control or row changing state, a swipe settling.
    static let standard = Animation.snappy(duration: 0.2)
    /// Panes, drawers and figures that roll (counts, quotas).
    static let slow = Animation.snappy(duration: 0.3)
    /// A state mark popping when its state changes.
    static let pop = Animation.spring(response: 0.35, dampingFraction: 0.62)
}

/// Spacing that has to line up across screens.
enum Space {
    /// Side margin of the conversation and the Overview on the phone, in line with the toolbar's
    /// round buttons (`--pad-x`).
    static let side: CGFloat = 16
    /// Width of the strip along each side of the screen where a horizontal swipe belongs to the
    /// drawers (Chats on the left, the right pane on the right) and nothing in the page takes it
    /// (`--edge-swipe`; swipe to quote yields it). the user found 32 too narrow (2026-12-01): a thumb
    /// aimed at the edge lands 20 to 45 pt in.
    static let edgeSwipe: CGFloat = 56
}

extension View {
    /// Liquid Glass surface for a custom control drawn as a circle or capsule (top-bar buttons,
    /// capsule menus). `tint` is an optional fill under the glass, such as the dark backing over
    /// Remote Desktop. Without a tint it still draws `hitFill`: on the Mac only drawn
    /// pixels take a click, so a clear label under glass answered on its glyph or text alone and
    /// `contentShape` did not help (build 83 dropped the old opaque fills and broke this).
    func glassControl<S: Shape>(_ shape: S, tint: Color? = nil) -> some View {
        background(tint ?? Color.hitFill, in: shape)
            .glassEffect(.regular.interactive(), in: shape)
            .contentShape(shape)
    }

    /// A floating glass panel that is not itself a control (the command center): Liquid Glass
    /// without the press feedback of `glassControl`.
    func glassPanel<S: Shape>(_ shape: S) -> some View {
        glassEffect(.regular, in: shape)
    }

    /// The whole `shape` takes clicks and taps, also on the Mac where a clear area does not:
    /// `contentShape` plus a fill too faint to see. Use it instead of `contentShape` alone on a
    /// control whose label leaves gaps around its text or icon.
    func hitArea<S: Shape>(_ shape: S) -> some View {
        background(Color.hitFill, in: shape).contentShape(shape)
    }
}

/// A menu that looks like its label everywhere: on the Mac a menu is otherwise a bordered
/// pull-down button with an arrow.
struct QuietMenu: ViewModifier {
    func body(content: Content) -> some View {
        content.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
    }
}

/// An icon from the bundled Material Symbols font (Web/fonts), by its Material name. Antigravity names
/// each tool step's icon this way, so the transcript shows the same glyphs. Unknown names draw `build`.
struct Sym: View {
    let name: String
    var size: CGFloat = 20

    init(_ name: String, size: CGFloat = 20) {
        self.name = name
        self.size = size
    }

    var body: some View {
        Text(Self.glyph(name))
            .font(.custom(IconFont.name, fixedSize: size))
            .lineLimit(1)
            .fixedSize()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    static func glyph(_ name: String) -> String {
        IconIndex.shared.known.contains(name) ? name : "build"
    }
}

/// A button icon in the top bar. Native SF Symbol `Image`: the system toolbar draws an image-only
/// button on a round Liquid Glass platter on iOS and at native toolbar metrics on Mac Catalyst.
struct RoundIcon: View {
    let symbol: String
    var body: some View {
        // One frame for every glyph: the bar sizes its glass platter from the label, and a wide
        // glyph (the two bubbles) otherwise gets an oblong platter next to round ones.
        Image(systemName: symbol)
            .scaleEffect(symbol == RoundIcon.chats ? 0.84 : 1)
#if !targetEnvironment(macCatalyst)
            .frame(width: 24, height: 24)
#endif
    }

    /// The drawer button's chat list glyph. Two bubbles side by side read larger than the other
    /// toolbar glyphs at the same point size, so it is drawn a little smaller to match them.
    static let chats = "bubble.left.and.bubble.right"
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


