import CoreText
import Observation
import SwiftUI
import UIKit

/// Material Symbols Rounded, bundled once as a font in `Web/fonts/` and drawn by name (its ligatures)
/// in SwiftUI and in the web view alike.
enum IconFont {
    static let name = "MaterialSymbolsRounded48pt-Regular"

    static func register() {
        guard let url = Bundle.main.url(forResource: "MaterialSymbolsRounded", withExtension: "ttf",
                                        subdirectory: "Web/fonts") else { return }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
    }
}

/// The icon font's names: `Web/icon-names.json`, every icon in the font. `Sym` and the page's `sym()`
/// draw unknown names as `build`. Loaded off the main thread so cold launch never blocks the first frame.
@MainActor
@Observable
final class IconIndex {
    static let shared = IconIndex()
    static let didLoadNotification = Notification.Name("SwarmIconIndexDidLoad")

    /// Core UI icons known before `icon-names.json` finishes parsing, so toolbar glyphs never flash as `build`.
    private static let builtinIcons: Set<String> = [
        "menu", "info", "hive", "chat_bubble", "chevron_right", "chevron_left", "arrow_back",
        "open_in_new", "close", "search", "check", "content_copy", "image", "lightbulb", "build",
        "reply", "settings", "add", "edit", "delete", "push_pin", "archive", "folder", "more_horiz",
        "smart_toy", "psychology", "terminal", "code", "description", "bug_report", "tune",
        "forum", "group", "person", "schedule", "warning", "error", "refresh", "send", "stop", "mic",
        "attach_file", "photo_library", "visibility", "visibility_off",
        "unfold_more", "unfold_less", "keyboard_arrow_down", "keyboard_arrow_right", "arrow_upward",
        "language", "computer", "arrow_forward", "ios_share", "tabs",
        "lock", "keyboard", "touch_app", "aspect_ratio", "link_off", "open_in_full", "palette",
        "dock_to_left", "right_panel_open", "right_panel_close",
        "article", "compare", "play_arrow", "pause", "check_circle", "splitscreen", "auto_awesome",
        "skip_previous", "skip_next", "replay", "filter_list", "mic_off", "graphic_eq",
    ]

    private(set) var known: Set<String> = builtinIcons
    /// Pre-serialized `window.SWARM_ICONS = new Set([...]);` built on the background thread.
    @ObservationIgnored private(set) var webScript: String?

    private init() {
        let url = Bundle.main.url(forResource: "icon-names", withExtension: "json", subdirectory: "Web")
        Task.detached(priority: .userInitiated) {
            let data = url.flatMap { try? Data(contentsOf: $0) } ?? Data("[]".utf8)
            let names = (try? JSONSerialization.jsonObject(with: data) as? [String]) ?? []
            let script = "window.SWARM_ICONS = new Set(\(String(decoding: data, as: UTF8.self)));"
            await MainActor.run {
                if !names.isEmpty { IconIndex.shared.known = Set(names) }
                IconIndex.shared.webScript = script
                NotificationCenter.default.post(name: IconIndex.didLoadNotification, object: nil)
            }
        }
    }
}

/// The colors a mark can take: the transit line colors, six more, and gray.
enum IconPalette {
    static let colors: [(name: String, hex: String)] = [
        ("Red", "#E63329"), ("Orange", "#ED7D0F"), ("Yellow", "#FAB800"), ("Green", "#2BA159"),
        ("Teal", "#00A89E"), ("Blue", "#0099D4"), ("Indigo", "#5E6AD2"), ("Purple", "#8F5EA3"),
        ("Pink", "#ED70A6"), ("Brown", "#A2845E"), ("Lime", "#84B819"), ("Navy", "#2F4B9C"),
        ("Magenta", "#B8309A"), ("Gray", "#8E8E93"),
    ]
    /// Automatic colors leave out gray, which reads as stopped.
    static let auto = colors.dropLast().map(\.hex)

    static func start(_ key: String) -> Int { hash(key) % auto.count }

    /// A stable small hash of a name or id, the same on every device.
    static func hash(_ key: String) -> Int {
        Int(key.unicodeScalars.reduce(UInt32(7)) { ($0 &* 31) &+ $1.value })
    }
}

/// An agent's or a conversation's mark: a bloub (`Bloub.swift`) of some shape and face, in a color.
/// Each part is picked by hand (stored by the runner) or automatically.
struct Look: Equatable {
    var shape: String = Bloub.round
    var face: String = Bloub.autoFaces[0]
    var hex: String
    /// A subagent: its parent's mark hollowed out (a tint inside, the color as outline and eyes).
    var hollow = false
    var color: Color { Color(hex: hex) }
}

@MainActor
enum Looks {
    /// A conversation: round, its face and color from its id.
    static func session(_ s: SessionSummary) -> Look {
        Look(shape: Bloub.valid(shape: s.shape) ?? Bloub.round,
             face: Bloub.valid(face: s.face) ?? Bloub.autoFaces[IconPalette.hash(s.id + "/face") % Bloub.autoFaces.count],
             hex: s.color ?? IconPalette.auto[IconPalette.start(s.id)])
    }

    /// Every member's look, by name. A coordinator is round; workers take the other shapes. Members
    /// that are still alive never share a shape (until there are more than seven) or a color: their
    /// hand picks are reserved first, then each takes the first free one from its name's own starting
    /// point. Colors come from the runner, which gives each member one when it first appears and keeps it,
    /// so they hold across launches and devices; only an older runner leaves the app to pick. The face
    /// follows the name. Stopped members are drawn gray, and take their first choice.
    /// A subagent takes its parent's look, hollow (`coordinator` is the lead's own, when known), and
    /// never holds a shape or a color of the pool.
    static func members(_ all: [Member], coordinator: Look? = nil) -> [String: Look] {
        let members = all.filter { !$0.isSubagent }
        let isAlive = { (m: Member) in AgentState(member: m.state) != .stopped }
        let alive = members.filter(isAlive)
        var shapes = Set(alive.compactMap { Bloub.valid(shape: $0.shape) })
        var colors = Set(alive.compactMap { $0.color ?? $0.autoColor })
        var out: [String: Look] = [:]
        for m in alive + members.filter({ !isAlive($0) }) {
            let live = isAlive(m)
            var shape = Bloub.valid(shape: m.shape)
            if shape == nil {
                if m.role == "coordinator" {
                    shape = Bloub.round
                } else {
                    let pool = Bloub.workerShapes
                    let first = IconPalette.hash(m.name) % pool.count
                    let free = live ? (0..<pool.count).map({ pool[(first + $0) % pool.count] }).first { !shapes.contains($0) } : nil
                    shape = free ?? pool[first]
                    if live { shapes.insert(shape!) }
                }
            }
            var hex = m.color ?? m.autoColor
            if hex == nil {
                let first = IconPalette.start(m.name)
                let pool = IconPalette.auto
                let free = live ? (0..<pool.count).map({ pool[(first + $0) % pool.count] }).first { !colors.contains($0) } : nil
                hex = free ?? pool[first]
                if live { colors.insert(hex!) }
            }
            let face = Bloub.valid(face: m.face) ?? Bloub.autoFaces[IconPalette.hash(m.name + "/face") % Bloub.autoFaces.count]
            out[m.name] = Look(shape: shape!, face: face, hex: hex!)
        }
        for m in all where m.isSubagent {
            let lead = coordinator ?? m.parentConversation.flatMap { sessionLook($0) }
            var look = (m.parent == "coordinator" ? lead : m.parent.flatMap { out[$0] })
                ?? Look(hex: IconPalette.auto[IconPalette.start(m.parent ?? m.name)])
            look.hollow = true
            out[m.name] = look
        }
        last.merge(out) { $1 }
        return out
    }

    /// The look a member got the last time its swarm was laid out, for places that see one member alone.
    static func member(_ m: Member) -> Look {
        if m.shape == nil, m.face == nil, m.color == nil, let hit = last[m.name],
           m.autoColor == nil || hit.hex == m.autoColor { return hit }
        return members([m])[m.name]!
    }

    private static var last: [String: Look] = [:]

    /// A conversation's own look by id (the app model's summaries), for a lead's subagents.
    static var sessionLook: (String) -> Look? = { _ in nil }
}


extension Color {
    init(hex: String) {
        let v = UInt32(hex.dropFirst(hex.hasPrefix("#") ? 1 : 0), radix: 16) ?? 0x8E8E93
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}

/// Native Apple radial activity indicator (`UIActivityIndicatorView`, rendered as macOS radial spokes
/// on Catalyst) with adaptive `.secondaryLabel` color so it stays legible in both light and dark
/// appearances without inheriting white selection tints or shrinking into an unreadable mini dot.
@MainActor
final class SpinnerContainerView: UIView {
    let indicator = UIActivityIndicatorView(style: .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        indicator.color = .secondaryLabel
        indicator.hidesWhenStopped = false
        indicator.startAnimating()
        addSubview(indicator)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        indicator.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }
}

struct NativeSpinner: UIViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    var size: CGFloat = 15

    /// Resolved by UIKit against the view's own traits, so the spokes follow light and dark even
    /// when SwiftUI does not update the view (rows that are reused or redrawn without a diff).
    private static let tint = UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.72) : UIColor(white: 0, alpha: 0.56)
    }

    func makeUIView(context: Context) -> SpinnerContainerView {
        let view = SpinnerContainerView()
        view.indicator.color = Self.tint
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ uiView: SpinnerContainerView, context: Context) {
        // A `.colorScheme` set on the SwiftUI side (a dark pane, say) reaches the UIKit view too.
        uiView.overrideUserInterfaceStyle = colorScheme == .dark ? .dark : .light
        let scale = size / 20
        uiView.indicator.transform = CGAffineTransform(scaleX: scale, y: scale)
        if !uiView.indicator.isAnimating { uiView.indicator.startAnimating() }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: SpinnerContainerView, context: Context) -> CGSize? {
        CGSize(width: size, height: size)
    }
}

/// Every agent's and conversation's mark: its bloub in its color (the user picked "shape by role",
/// 2026-11-28). Its eyes rest open, up and to the right; working, they look about; watching a
/// background task, they look down at it; speaking (reply text streaming in), the bloub turns into
/// three hopping dots. Waiting on the user it carries an orange dot; stopped, its own color fades toward gray and its eyes are two lines.
struct AgentIcon: View {
    let look: Look
    var size: CGFloat = 24
    var state: AgentState? = nil
    /// Unread: a blue dot at the same spot; a question waiting on you (orange) wins.
    var unread = false
    /// A small spinner at the same spot while it works or speaks (after both dots). The badge is part
    /// of the mark everywhere it shows (the user, 2026-11-28); the page draws the same (`Bloub.svg`).
    var spinner = true

    var body: some View {
        let _ = Perf.count("body.AgentIcon")
        BloubMark(shape: look.shape, face: look.face,
                  color: state == .stopped ? look.color.mix(with: Color(.systemGray3), by: 0.55) : look.color,
                  size: size, motion: motion,
                  key: "\(look.shape)/\(look.face)/\(look.hex)", hollow: look.hollow)
            .overlay(alignment: .topTrailing) {
                if state == .asking || unread {
                    Circle().fill(state == .asking ? Color.orange : Color.accentColor)
                        .frame(width: max(8, size * 0.32), height: max(8, size * 0.32))
                        .overlay(Circle().stroke(Color.paper, lineWidth: 2))
                        .offset(x: size * 0.06, y: -size * 0.06)
                } else if spinner, state == .working || state == .speaking {
                    let d = max(11, size * 0.5)
                    NativeSpinner(size: d - 2)
                        .frame(width: d, height: d)
                        .background(Color.paper, in: .circle)
                        .offset(x: size * 0.14, y: -size * 0.14)
                }
            }
            .accessibilityHidden(true)
    }

    private var motion: Bloub.Motion {
        switch state {
        case .speaking: .speaking
        case .working: .working
        case .watching: .watching
        case .asking: .asking
        case .stopped: .stopped
        default: .still
        }
    }
}

