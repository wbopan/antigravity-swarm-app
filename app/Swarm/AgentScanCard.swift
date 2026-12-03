import SwiftUI

/// The top of the Overview: the agent the pane is about, as a card. Its mark drawn as a 3D wireframe
/// (its own outline puffed into a pillow), which a line scans from top to bottom once when the card
/// shows another agent, while its figures fade in beside it, two by two: how it performs (cache
/// hits, time to first token, context, working time). Then who it sits under and whom it started.
/// Nothing the chat already shows (name, what it is doing, model, folder). the user picked this
/// ("A 扫描名片", then the 2x2 "A2") on 2026-12-01; the figures went quiet, in the mark's color, the
/// same evening.
struct AgentScanCard: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    @Environment(\.colorScheme) private var colorScheme

    struct Agent: Identifiable {
        let member: Member
        let look: Look
        var label: String
        var id: String { member.id }
    }

    /// The conversation this card is about.
    let id: String
    let name: String
    let look: Look
    let state: AgentState
    let parent: Agent?
    let started: [Agent]
    let onOpen: (Member) -> Void

    @State private var info: SessionInfo?
    /// How far the reveal is: 0 nothing but the mesh, then each figure, then who it sits with.
    @State private var shown = 9

    private static let stage: CGFloat = 128

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                guard !nav.isIgnoringDrawerTap else { return }
                nav.keys.details = id
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        WireframeMark(look: look, size: Self.stage, turning: state.isBusy, scanKey: id)
                            .frame(width: Self.stage, height: Self.stage)
                            .background(Color.primary.opacity(0.04), in: .rect(cornerRadius: Corner.tile))
                            .accessibilityLabel(name)
                        figures
                        .frame(height: Self.stage)
                    }
                }
                .padding(.bottom, parent != nil || !started.isEmpty ? 12 : 0)
                .hitArea(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Details")

            if parent != nil || !started.isEmpty {
                Divider()
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    if let parent {
                        GridRow {
                            relationLabel("Parent")
                            chip(parent)
                        }
                    }
                    if !started.isEmpty {
                        GridRow(alignment: .top) {
                            relationLabel("Started")
                            FlowLayout(spacing: 6, lineSpacing: 6) {
                                // Past six the names would fill the card: marks only, the names are in
                                // Progress and Agents below.
                                ForEach(started) { a in
                                    if started.count > 6 { mark(a) } else { chip(a) }
                                }
                            }
                        }
                    }
                }
                .padding(.top, 12)
                .opacity(shown > 4 ? 1 : 0)
            }
        }
        .padding(12)
        .task(id: id) { await reveal() }
        .task(id: "\(id)|\(state.isBusy)") { await load() }
    }

    // MARK: Figures

    private struct Metric {
        var label: String
        var value: String
        /// What the hairline under it shows: one share of it, or one per kind side by side.
        var shares: [Double]
    }

    /// What fills the context, one line per kind, shown on hover (Details has it too).
    private var contextHelp: String {
        guard let c = info?.context else { return "" }
        return c.groups.filter { $0.tokens > 0 }.map { "\($0.name) \(compact($0.tokens))" }.joined(separator: "\n")
    }

    private var metrics: [Metric] {
        let t = info?.tokens
        let hit: Double? = t.flatMap { $0.input + $0.cached > 0 ? Double($0.cached) / Double($0.input + $0.cached) : nil }
        let first = info?.time?.groups.first { $0.key == "first_token" }?.seconds
        let calls = info?.calls ?? 0
        let ttft: Double? = first.flatMap { calls > 0 ? $0 / Double(calls) : nil }
        // The context line is split by what fills it, as shares of the window.
        let ctx: [Double] = info?.context.map { c in
            guard c.max > 0 else { return [] }
            let kinds = c.groups.filter { $0.tokens > 0 }.map { Double($0.tokens) / Double(c.max) }
            return kinds.isEmpty ? [Double(c.used) / Double(c.max)] : kinds
        } ?? []
        let time = info?.time
        return [
            Metric(label: "Cache Hit", value: hit.map { "\(Int(($0 * 100).rounded()))%" } ?? "–", shares: [hit ?? 0]),
            // Ten seconds to the first token fills the line.
            Metric(label: "First Token", value: ttft.map(StepText.duration) ?? "–", shares: [ttft.map { $0 / 10 } ?? 0]),
            Metric(label: "Context", value: info?.context.map { compact($0.used) } ?? "–", shares: ctx),
            Metric(label: "Worked", value: time.map { StepText.span($0.total) } ?? "–",
                   shares: time.map { tm in tm.total > 0 ? tm.groups.map { $0.seconds / tm.total } : [] } ?? []),
        ]
    }

    /// The mark's color as the wireframe draws it.
    private var markColor: Color { colorScheme == .dark ? look.color.mix(with: .white, by: 0.38) : look.color }

    private func seen(_ i: Int) -> Double { shown > i ? 1 : 0 }

    /// Quiet on purpose ("安安静静地放在角落"): no tiles, type a size down in the mark's color at low
    /// opacity, a hairline under each figure instead of a colored bar.
    private var figures: some View {
        let ms = metrics
        return Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 18) {
            ForEach(0..<2, id: \.self) { row in
                GridRow {
                    ForEach(0..<2, id: \.self) { col in
                        let i = row * 2 + col
                        figure(ms[i]).help(i == 2 ? contextHelp : "").opacity(seen(i))
                    }
                }
            }
        }
        .padding(.leading, 4)
    }

    private func figure(_ m: Metric) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(m.label)
                .font(.ui(size: 11))
                .foregroundStyle(markColor.opacity(0.55))
                .lineLimit(1)
            Text(m.value)
                .font(.ui(size: 16))
                .monospacedDigit()
                .foregroundStyle(markColor.opacity(0.85))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            GeometryReader { g in
                let parts = m.shares.map { min(1, max(0, $0)) }
                ZStack(alignment: .leading) {
                    Rectangle().fill(markColor.opacity(0.12))
                    HStack(spacing: 1) {
                        ForEach(Array(parts.enumerated()), id: \.offset) { k, p in
                            // Parts of a split line step down in the mark's color, one tint for all kinds.
                            Rectangle().fill(markColor.opacity(0.5 - Double(k) * 0.08))
                                .frame(width: max(0, g.size.width * p - 1))
                        }
                    }
                }
            }
            .frame(height: 1.5)
            .padding(.top, 3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(Motion.slow, value: m.value)
    }

    // MARK: Parent and started

    private func relationLabel(_ text: String) -> some View {
        Text(text)
            .font(.ui(size: 14))
            .foregroundStyle(Color.ink2)
            .frame(minHeight: 30)
    }

    private func chip(_ a: Agent) -> some View {
        Button {
            guard !nav.isIgnoringDrawerTap else { return }
            onOpen(a.member)
        } label: {
            HStack(spacing: 6) {
                AgentIcon(look: a.look, size: 20, state: model.agentState(a.member), spinner: false)
                Text(a.label)
                    .font(.ui(size: 14, weight: .medium))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
            }
            .padding(.leading, 6)
            .padding(.trailing, 11)
            .frame(height: 30)
            .background(Color(.tertiarySystemFill), in: Capsule())
            .hitArea(Capsule())
        }
        .buttonStyle(ChipPressStyle())
        .disabled(a.member.conversation == nil)
        .contextMenu { if let conv = a.member.conversation { AgentMenu(id: conv) } }
    }

    private func mark(_ a: Agent) -> some View {
        Button {
            guard !nav.isIgnoringDrawerTap else { return }
            onOpen(a.member)
        } label: {
            AgentIcon(look: a.look, size: 26, state: model.agentState(a.member), spinner: false)
                .frame(width: 30, height: 30)
                .hitArea(.circle)
        }
        .buttonStyle(ChipPressStyle())
        .accessibilityLabel(a.label)
        .contextMenu { if let conv = a.member.conversation { AgentMenu(id: conv) } }
    }

    // MARK: Loading

    /// The scan takes about 1.2 s; the figures come in one by one as the line passes, and last who
    /// it sits with. Opacity only: the card keeps its size throughout.
    private func reveal() async {
        guard !UIAccessibility.isReduceMotionEnabled else { shown = 9; return }
        shown = 0
        for (step, wait) in [(1, 0.35), (2, 0.15), (3, 0.15), (4, 0.15), (9, 0.2)] {
            try? await Task.sleep(for: .seconds(wait))
            if Task.isCancelled { return }
            withAnimation(Motion.arrive) { shown = step }
        }
    }

    /// The figures come from the runner; while the agent works they are read again every minute.
    private func load() async {
        if info?.id != id { info = nil }
        while !Task.isCancelled {
            if let fresh = try? await model.api.info(id) {
                withAnimation(Motion.slow) { info = fresh }
            }
            guard state.isBusy else { return }
            try? await Task.sleep(for: .seconds(60))
        }
    }
}

/// A chip greys while pressed, like the rows around it.
private struct ChipPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.55 : 1)
    }
}

// MARK: - The wireframe

/// An agent's mark as a 3D wireframe: its outline puffed into a pillow (as deep as a ball at the
/// middle, flat at the rim), cut by a grid of planes across and down, and turned to one side.
/// A scan line runs down it once when `scanKey` changes; above the line the mesh is lit, below it faint.
/// It turns slowly from side to side while the agent works, and holds still otherwise.
struct WireframeMark: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let look: Look
    let size: CGFloat
    let turning: Bool
    let scanKey: String

    @State private var scanStart: Date?

    private static let scanTime = 1.1

    var body: some View {
        let animating = !reduceMotion && (turning || scanStart != nil)
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animating)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let scan = scanStart.map { min(1, context.date.timeIntervalSince($0) / Self.scanTime) }
            Canvas { g, box in
                draw(&g, box: box, t: t, scan: scan)
            }
        }
        .task(id: scanKey) {
            guard !reduceMotion else { return }
            scanStart = Date()
            try? await Task.sleep(for: .seconds(Self.scanTime))
            if !Task.isCancelled { scanStart = nil }
        }
        .accessibilityHidden(true)
    }

    private func draw(_ g: inout GraphicsContext, box: CGSize, t: Double, scan: Double?) {
        guard let mesh = WireMesh.of(shape: look.shape, face: look.face) else { return }
        let color = colorScheme == .dark ? look.color.mix(with: .white, by: 0.38) : look.color
        let swing = turning && !reduceMotion ? sin(t * 0.6) * 16 : 0
        let yaw = (-26 + swing) * Double.pi / 180, pitch = 16 * Double.pi / 180
        let k = size * 0.36 / 100
        let o = CGPoint(x: box.width / 2, y: box.height / 2 - size * 0.03)
        let cy = cos(yaw), sy = sin(yaw), cp = cos(pitch), sp = sin(pitch)
        func project(_ v: SIMD3<Double>) -> (CGPoint, Double) {
            let x = v.x * cy + v.z * sy
            var z = -v.x * sy + v.z * cy
            let y = v.y * cp - z * sp
            z = v.y * sp + z * cp
            let p = 520 / (520 - z)
            return (CGPoint(x: o.x + x * k * p, y: o.y + y * k * p), z)
        }
        let scanY = scan.map { o.y + (-118 + 236 * $0) * k }

        // The scanner's plate under it.
        var plate = g
        plate.translateBy(x: o.x, y: o.y + 116 * k)
        plate.scaleBy(x: 1, y: 0.24)
        for r in 1...3 {
            let d = 40 * k * CGFloat(r)
            plate.stroke(Path(ellipseIn: CGRect(x: -d, y: -d, width: d * 2, height: d * 2)),
                         with: .color(color.opacity(0.28 / Double(r))), lineWidth: 1 / 0.6)
        }

        // Every segment goes into one of a few paths by how near it is and where the scan is, so a
        // frame strokes five paths, not thousands of segments.
        var layers = Array(repeating: Path(), count: 4)
        var lit = Path(), outline = Path()
        func add(_ a: (CGPoint, Double), _ b: (CGPoint, Double), into extra: inout Path?) {
            let mid = (a.1 + b.1) / 2, depth = max(0, min(1, (mid + 90) / 180))
            if let scanY {
                let y = (a.0.y + b.0.y) / 2
                if abs(y - scanY) < 5 { lit.move(to: a.0); lit.addLine(to: b.0); return }
                if y > scanY { layers[0].move(to: a.0); layers[0].addLine(to: b.0); return }
            }
            if extra != nil { extra!.move(to: a.0); extra!.addLine(to: b.0); return }
            let i = min(3, Int(depth * 4))
            layers[i].move(to: a.0)
            layers[i].addLine(to: b.0)
        }
        var none: Path? = nil
        for line in mesh.lines {
            var prev: (CGPoint, Double)?
            for v in line {
                let p = project(v)
                if let prev { add(prev, p, into: &none) }
                prev = p
            }
        }
        var rim: Path? = Path()
        let ring = mesh.rim.map(project)
        for i in ring.indices { add(ring[i], ring[(i + 1) % ring.count], into: &rim) }
        outline = rim ?? Path()

        let alphas = scanY == nil ? [0.2, 0.42, 0.66, 0.9] : [0.16, 0.42, 0.66, 0.9]
        let widths: [CGFloat] = [0.6, 0.8, 1, 1.15]
        for i in 0..<4 { g.stroke(layers[i], with: .color(color.opacity(alphas[i])), lineWidth: widths[i]) }
        g.stroke(outline, with: .color(color.opacity(0.95)), lineWidth: 1.3)

        // The eyes on its face.
        let faceLit = scanY.map { o.y - 40 * k < $0 } ?? true
        for e in mesh.eyes {
            let (c, _) = project(e.center)
            let w = e.size.width * k * 0.42, h = e.size.height * k * 0.5
            g.fill(Path(ellipseIn: CGRect(x: c.x + sy * 2 - w, y: c.y - h, width: w * 2, height: h * 2)),
                   with: .color(color.opacity(faceLit ? 1 : 0.25)))
        }

        if let scanY, let scan, scan < 1 {
            g.stroke(lit, with: .color(color), lineWidth: 1.8)
            var line = Path()
            line.move(to: CGPoint(x: 0, y: scanY))
            line.addLine(to: CGPoint(x: box.width, y: scanY))
            g.stroke(line, with: .linearGradient(Gradient(stops: [.init(color: color.opacity(0), location: 0), .init(color: color, location: 0.2),
                                                                  .init(color: color, location: 0.8), .init(color: color.opacity(0), location: 1)]),
                                                 startPoint: .zero, endPoint: CGPoint(x: box.width, y: 0)), lineWidth: 1.2)
            g.fill(Path(CGRect(x: 0, y: scanY - 24, width: box.width, height: 24)),
                   with: .linearGradient(Gradient(colors: [color.opacity(0), color.opacity(0.16)]),
                                         startPoint: CGPoint(x: 0, y: scanY - 24), endPoint: CGPoint(x: 0, y: scanY)))
        }

        // The scanner frame's corners.
        let m: CGFloat = 6, l: CGFloat = 10
        var ticks = Path()
        for (x, y, dx, dy) in [(m, m, 1.0, 1.0), (box.width - m, m, -1, 1), (m, box.height - m, 1, -1), (box.width - m, box.height - m, -1, -1)] {
            ticks.move(to: CGPoint(x: x, y: y + dy * l))
            ticks.addLine(to: CGPoint(x: x, y: y))
            ticks.addLine(to: CGPoint(x: x + dx * l, y: y))
        }
        g.stroke(ticks, with: .color(color.opacity(0.45)), lineWidth: 1.2)
    }
}

/// The pillow of one mark, in bloub's units (ball radius 100), made once per shape and face.
@MainActor
private struct WireMesh {
    struct Eye { var center: SIMD3<Double>; var size: CGSize }

    var lines: [[SIMD3<Double>]]
    var rim: [SIMD3<Double>]
    var eyes: [Eye]

    private static var cache: [String: WireMesh] = [:]

    static func of(shape: String, face: String) -> WireMesh? {
        let key = "\(shape)/\(face)"
        if let hit = cache[key] { return hit }
        guard let f = Bloub.frame(shape: shape, face: face), f.points.count >= 6 else { return nil }
        let mesh = make(f)
        cache[key] = mesh
        return mesh
    }

    nonisolated private static func make(_ f: Bloub.Frame) -> WireMesh {
        let b = f.points, n = b.count / 2
        var cx = 0.0, cy = 0.0
        for i in 0..<n { cx += b[2 * i]; cy += b[2 * i + 1] }
        cx /= Double(n); cy /= Double(n)
        // The outline's radius by angle, to tell how far out a point of the grid lies.
        let polar = (0..<n).map { i -> (Double, Double) in
            let x = b[2 * i] - cx, y = b[2 * i + 1] - cy
            return (atan2(y, x), hypot(x, y))
        }.sorted { $0.0 < $1.0 }
        func radius(_ a: Double) -> Double {
            guard let hi = polar.firstIndex(where: { $0.0 >= a }) else { return lerp(polar[polar.count - 1], polar[0], a) }
            return lerp(polar[(hi - 1 + polar.count) % polar.count], polar[hi], a)
        }
        func lerp(_ lo: (Double, Double), _ hi: (Double, Double), _ a: Double) -> Double {
            let span = (hi.0 - lo.0 + 2 * .pi).truncatingRemainder(dividingBy: 2 * .pi)
            let u = span > 1e-6 ? min(1, (a - lo.0 + 2 * .pi).truncatingRemainder(dividingBy: 2 * .pi) / span) : 0
            return lo.1 + (hi.1 - lo.1) * u
        }
        let depth = 62.0
        func z(_ x: Double, _ y: Double) -> Double? {
            let r = hypot(x, y) / radius(atan2(y, x))
            return r >= 1 ? nil : depth * pow(1 - r * r, 1 / 2.4)
        }
        var lines: [[SIMD3<Double>]] = []
        let reach = 124.0
        for side in [-1.0, 1.0] {
            for q in stride(from: -reach + 6, through: reach, by: 20) {
                for down in [false, true] {
                    var run: [SIMD3<Double>] = []
                    for u in stride(from: -reach, through: reach, by: 3) {
                        let x = down ? q : u, y = down ? u : q
                        if let h = z(x, y) {
                            run.append(SIMD3(x, y, side * h))
                        } else if !run.isEmpty {
                            lines.append(run); run = []
                        }
                    }
                    if run.count > 1 { lines.append(run) }
                }
            }
        }
        let rim = (0..<n).map { SIMD3(b[2 * $0] - cx, b[2 * $0 + 1] - cy, 0) }
        let eyes = f.eyes.map { e in
            Eye(center: SIMD3((e.transform.tx - cx) * 0.92, (e.transform.ty - cy) * 0.92, depth * 0.86), size: e.size)
        }
        return WireMesh(lines: lines, rim: rim, eyes: eyes)
    }
}
