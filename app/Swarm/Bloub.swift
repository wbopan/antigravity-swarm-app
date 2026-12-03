import SwiftUI

/// The marks of agents and conversations: bloubs (github.com/jeremy-prt/bloub, MIT), a filled shape
/// with two solid white eyes on it. `Web/bloub-data.js` holds one resting frame of bloub's engine per shape
/// and face, built by `scripts/bloub_tables.ts` (a `window.BLOUB_DATA = {...};` line, read here as JSON);
/// `Web/bloub.js` draws the same tables in the page.
enum Bloub {
    static let round = "cercle"
    /// Workers' shapes, in the order a name's hash walks them: pebble, squircle, capsule, hexagon,
    /// drop, cloud, triangle.
    static let workerShapes = ["galet", "squircle", "capsule", "hexagone", "goutte", "nuage", "triangle"]
    static let shapes = [round] + workerShapes
    /// Faces an agent can wear; friendly ones only.
    static let faces = ["neutre", "attentif", "heureux", "curieux", "fier", "timide", "excite", "surpris", "blase"]
    /// Everyone wears the plain upright capsules by default (the user, after Grok Bot); the eyes change
    /// shape with what the agent does (`Eye`). Other faces can still be picked by hand.
    static let autoFaces = ["attentif"]

    static func valid(shape: String?) -> String? { shape.flatMap { shapes.contains($0) ? $0 : nil } }
    static func valid(face: String?) -> String? { face.flatMap { faces.contains($0) ? $0 : nil } }

    struct Frame {
        let outline: Path
        /// The outline's points, x and y in turn, for keeping the eyes inside.
        let points: [Double]
        /// Each eye: its capsule's size and where it sits, looking where bloub rests its gaze.
        let eyes: [(size: CGSize, transform: CGAffineTransform)]
        /// The two eyes at each point of the gaze grid, 16 numbers a point (`Grid`).
        let turned: [Double]
        /// How far the face is pulled in at each eye scale (`shift`).
        var shifts: [CGFloat: CGPoint] = [:]
    }

    /// bloub keeps the eyes on a sphere, so a turned head moves, narrows and tilts them. The tables
    /// hold the eyes at every point of this grid (degrees, yaw outer); in between, interpolate.
    private struct Grid { var yaw: [Double] = [], pitch: [Double] = [] }
    private static var grid: Grid { tables.grid }
    /// Where bloub's eyes rest: up and to the right (yaw right, pitch up, degrees).
    static let rest = CGPoint(x: 28.49, y: 28.62)

    /// Half the drawn box in bloub's units (ball radius 100): room for the triangle's tip.
    static let half: CGFloat = 112

    /// Loaded on first use; the file is about 280 KB.
    private static var frames: [String: Frame] { tables.frames }
    private static let tables: (frames: [String: Frame], grid: Grid) = {
        var grid = Grid()
        guard let url = Bundle.main.url(forResource: "bloub-data", withExtension: "js", subdirectory: "Web"),
              let text = try? String(contentsOf: url, encoding: .utf8),
              let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"),
              let doc = try? JSONSerialization.jsonObject(with: Data(text[open...close].utf8)) as? [String: Any],
              let rest = doc["rest"] as? [String: [String: Any]] else { return ([:], grid) }
        if let g = doc["gaze"] as? [String: [Double]], let y = g["yaw"], let p = g["pitch"], y.count > 1, p.count > 1 {
            grid = Grid(yaw: y, pitch: p)
        }
        var out: [String: Frame] = [:]
        for (key, entry) in rest {
            guard let b = entry["b"] as? [Double], let e = entry["e"] as? [[Double]] else { continue }
            let eyes = e.filter { $0.count == 8 }.map { v in
                (CGSize(width: v[0], height: v[1]),
                 CGAffineTransform(a: v[2], b: v[3], c: v[4], d: v[5], tx: v[6], ty: v[7]))
            }
            var f = Frame(outline: outline(b), points: b, eyes: eyes, turned: entry["g"] as? [Double] ?? [])
            for k: CGFloat in [1, 1.2, 1.35] { f.shifts[k] = shift(f, k: k) }
            out[key] = f
        }
        return (out, grid)
    }()

    static func frame(shape: String, face: String) -> Frame? {
        frames["\(shape)/\(face)"] ?? frames["\(round)/\(faces[0])"]
    }

    /// Closed Catmull-Rom through the outline points, tension 1/6 (bloub's `closedPath`).
    private static func outline(_ b: [Double]) -> Path {
        let n = b.count / 2
        guard n >= 3 else { return Path() }
        let p = { (i: Int) -> CGPoint in let j = ((i % n) + n) % n; return CGPoint(x: b[j * 2], y: b[j * 2 + 1]) }
        var path = Path()
        path.move(to: p(0))
        for i in 0..<n {
            let p0 = p(i - 1), p1 = p(i), p2 = p(i + 1), p3 = p(i + 2)
            path.addCurve(to: p2,
                          control1: CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6),
                          control2: CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6))
        }
        path.closeSubpath()
        return path
    }

    /// Small marks get a bigger face: at 12 to 24 points bloub's own eyes would be two specks.
    static func eyeScale(_ size: CGFloat) -> CGFloat { size <= 24 ? 1.35 : size <= 40 ? 1.2 : 1 }

    // Motion (the user, 2026-11-28, after Grok Bot's own design): at rest the eyes look up and to the
    // right and stay still, without blinking. Working, the head turns unhurriedly to look about,
    // overshoots a touch and settles, keeps drifting while it holds, leans the body toward where it looks and gives
    // a small bob, often blinking as it turns. Watching a background task, it looks down at it and
    // follows it slowly. Speaking, the bloub becomes three dots that hop like a typing indicator.
    // The eyes never stay closed; their shapes change with what the agent does (`Eye`).
    /// `asking` and `stopped` hold still like `still`, with their own eye shapes.
    enum Motion { case still, asking, stopped, speaking, working, watching
        var moves: Bool { self == .speaking || self == .working || self == .watching }
    }

    // Eye shapes (the user, after Grok Bot: plain capsule eyes that keep changing shape, like the lenses
    // of a Spider-Man or Deadpool mask). Each eye is its capsule with two lids cut into it: `top` and
    // `bot` lower the top lid and raise the bottom one (fractions of its height), `tilt` slants the top
    // lid down toward the nose (focused) or away from it (pleading), `arc` bows the bottom lid up into
    // a happy arch, and `wx`, `hy` stretch the capsule. `Web/bloub.js` has the same table.
    struct Eye {
        var top: CGFloat = 0, tilt: CGFloat = 0, bot: CGFloat = 0, arc: CGFloat = 0, wx: CGFloat = 1, hy: CGFloat = 1
        func mixed(to b: Eye, _ q: CGFloat) -> Eye {
            let m = { (x: CGFloat, y: CGFloat) in x + (y - x) * q }
            return Eye(top: m(top, b.top), tilt: m(tilt, b.tilt), bot: m(bot, b.bot), arc: m(arc, b.arc), wx: m(wx, b.wx), hy: m(hy, b.hy))
        }
    }
    /// Both eyes' shapes: left eye, right eye.
    typealias Face = [Eye]
    private static func both(_ e: Eye) -> Face { [e, e] }
    static let plainFace = both(Eye())
    private static let focusFace = both(Eye(top: 0.28, tilt: 0.34, wx: 1.3))       // brows down at the nose
    private static let thinkFace = both(Eye(wx: 1.35, hy: 0.42))                  // a squint
    private static let curiousFace = [Eye(wx: 1.15, hy: 1.12), Eye(top: 0.4, tilt: -0.22, wx: 1.3)]
    private static let peerFace = both(Eye(bot: 0.34, wx: 1.35, hy: 0.8))          // watching: lower lids up
    private static let happyFace = both(Eye(arc: 0.55, wx: 1.6, hy: 0.7))          // just finished
    private static let askFace = both(Eye(top: 0.04, tilt: -0.24, wx: 1.2, hy: 1.12)) // waiting on you
    private static let stoppedFace = both(Eye(wx: 1.45, hy: 0.2))                  // two lines
    private static func mixed(_ a: Face, _ b: Face, _ q: CGFloat) -> Face { zip(a, b).map { $0.mixed(to: $1, q) } }
    /// Working changes face at most turns.
    private static func workingFace(_ seed: UInt32, _ i: Int) -> Face {
        let r = rnd(seed, i, 20)
        if r < 0.75 { return plainFace }
        if r < 0.79 { return focusFace }
        if r < 0.915 { return thinkFace }
        return rnd(seed, i, 21) < 0.5 ? curiousFace : curiousFace.reversed()
    }
    /// Watching (eyes down on a background task) mostly keeps plain eyes, now and then another face.
    private static func watchingFace(_ seed: UInt32, _ i: Int) -> Face {
        let r = rnd(seed, i, 22)
        if r < 0.8 { return plainFace }
        if r < 0.875 { return peerFace }
        if r < 0.935 { return thinkFace }
        if r < 0.99 { return rnd(seed, i, 21) < 0.5 ? curiousFace : curiousFace.reversed() }
        return focusFace
    }
    /// Seconds of the happy face after a turn ends, before it eases back to plain over 0.4 s.
    static let cheer = 1.6
    static func cheerFace(after c: Double, then face: Face) -> Face {
        c < cheer + 0.4 ? mixed(happyFace, face, CGFloat(max(0, (c - cheer) / 0.4))) : face
    }

    /// What a mark shows at one moment: the head's turn, how open the eyes are, the body's lean and
    /// bob, and the eyes' shapes.
    struct Pose {
        /// Yaw (right) and pitch (up) in degrees.
        var gaze = Bloub.rest
        var lid: CGFloat = 1
        var lean = CGPoint.zero
        var bob: CGFloat = 0
        var face = Bloub.plainFace

        func mixed(to b: Pose, _ q: CGFloat) -> Pose {
            let m = { (x: CGFloat, y: CGFloat) in x + (y - x) * q }
            return Pose(gaze: CGPoint(x: m(gaze.x, b.gaze.x), y: m(gaze.y, b.gaze.y)), lid: m(lid, b.lid),
                        lean: CGPoint(x: m(lean.x, b.lean.x), y: m(lean.y, b.lean.y)), bob: m(bob, b.bob),
                        face: Bloub.mixed(face, b.face, q))
        }
    }

    /// One kind of looking about: holds of `hold + spread * random` seconds, turns of `turn` seconds
    /// that overshoot by `back` (0: none), and a drift of `drift` while holding.
    private struct Saccades { let hold: Double, spread: Double, turn: Double, back: Double, drift: Double }
    private static let working = Saccades(hold: 0.9, spread: 1.4, turn: 0.65, back: 0.6, drift: 1)
    private static let watching = Saccades(hold: 2.2, spread: 1.4, turn: 0.8, back: 0, drift: 0.5)

    /// A stable small seed for a mark, so marks side by side don't move in step.
    static func seed(_ key: String) -> UInt32 {
        key.unicodeScalars.reduce(UInt32(2166136261)) { ($0 ^ $1.value) &* 16777619 }
    }

    private static func rnd(_ seed: UInt32, _ i: Int, _ j: Int) -> Double {
        var x = seed ^ (UInt32(truncatingIfNeeded: i + 1013) &* 0x9e3779b1) ^ (UInt32(truncatingIfNeeded: j + 7) &* 0x85ebca77)
        x ^= x >> 16; x = x &* 0x7feb352d; x ^= x >> 15; x = x &* 0x846ca68b; x ^= x >> 16
        return Double(x) / 4294967296
    }

    /// Fixed-length slots, each starting a little late at random: any time maps to its slot directly.
    private static func slot(_ s: Saccades, seed: UInt32, at t: Double) -> (i: Int, f: Double, start: Double) {
        let mean = s.hold + s.spread / 2
        let start = { (j: Int) -> Double in Double(j) * mean + rnd(seed, j, 2) * (mean - s.turn) * 0.8 }
        var i = Int(floor(t / mean))
        if t < start(i) { i -= 1 }
        return (i, t - start(i), start(i))
    }

    // Blinks: 0.17 s, closing faster than opening. Each agent blinks only in its own lane of a 3 s
    // cycle (12 lanes of 0.25 s), so two agents never blink together unless they share a lane.
    private static let blinkTime = 0.17, laneTime = 0.25, lanes: UInt32 = 12
    /// The start of this mark's first lane at or after `t`.
    private static func inLane(_ seed: UInt32, _ t: Double) -> Double {
        let lane = Double(seed % lanes) * laneTime, cycle = laneTime * Double(lanes)
        return ceil((t - lane) / cycle) * cycle + lane
    }
    private static func lid(_ q: Double) -> CGFloat {
        q < 0 || q > 1 ? 1 : CGFloat(q < 0.45 ? 1 - q / 0.45 : (q - 0.45) / 0.55)
    }
    private static let watchingBlinkSlot = 4.6

    private static func blink(_ motion: Motion, seed: UInt32, at t: Double) -> CGFloat {
        if motion == .working {
            // most turns blink, in the first lane after the turn starts (which can fall in the next hold)
            let (i, _, s0) = slot(working, seed: seed, at: t)
            var out: CGFloat = rnd(seed, i, 11) < 0.6 ? lid((t - inLane(seed, s0)) / blinkTime) : 1
            let p0 = slot(working, seed: seed, at: s0 - 0.01).start
            if rnd(seed, i - 1, 11) < 0.6 { out = min(out, lid((t - inLane(seed, p0)) / blinkTime)) }
            return out
        }
        // watching: one blink in most slots
        let len = watchingBlinkSlot
        let i = Int(floor(t / len))
        guard rnd(seed, i, 12) <= 0.85 else { return 1 }
        return lid((t - inLane(seed, Double(i) * len + 0.2 + rnd(seed, i, 13) * (len - 3.8))) / blinkTime)
    }

    /// The mark at time `t`. `safe` pulls a gaze back until the eyes fit inside the face.
    static func pose(_ motion: Motion, seed: UInt32, at t: Double, safe: (CGPoint) -> CGPoint) -> Pose {
        let s: Saccades
        switch motion {
        case .working: s = working
        case .watching: s = watching
        case .asking: return Pose(face: askFace)
        case .stopped: return Pose(face: stoppedFace)
        default: return Pose()
        }
        let target = { (i: Int) -> CGPoint in
            if motion == .watching { return i % 2 != 0 ? CGPoint(x: -14, y: -28) : CGPoint(x: 14, y: -26) }
            // anywhere on the face, but no further from straight ahead than the resting look (40 degrees)
            var p = CGPoint(x: -38 + rnd(seed, i, 6) * 76, y: -30 + rnd(seed, i, 7) * 68)
            let r = hypot(p.x, p.y)
            if r > 40 { p.x *= 40 / r; p.y *= 40 / r }
            return p
        }
        let (i, f, _) = slot(s, seed: seed, at: t)
        let a = safe(target(i - 1)), b = safe(target(i))
        let p = min(1, max(0, f / s.turn)) - 1
        let k = CGFloat(1 + p * p * ((s.back + 1) * p + s.back))  // ease out, overshooting by `back`
        let ph = rnd(seed, 0, 9) * 6.28
        let dYaw = CGFloat((3.5 * sin(t * 1.64 + ph) + 1.5 * sin(t * 3.9 + ph * 2)) * s.drift)
        let dPitch = CGFloat((2.5 * sin(t * 1.3 + ph * 3) + 1.2 * sin(t * 3.2 + ph)) * s.drift)
        let gaze = CGPoint(x: a.x + (b.x - a.x) * k + dYaw, y: a.y + (b.y - a.y) * k + dPitch)
        let pick = motion == .watching ? watchingFace : workingFace
        let face = mixed(pick(seed, i - 1), pick(seed, i), CGFloat(1 - pow(1 - min(1, f / (motion == .watching ? 0.5 : 0.3)), 3)))
        return Pose(gaze: gaze, lid: blink(motion, seed: seed, at: t),
                    lean: CGPoint(x: (gaze.x - rest.x) * 0.12, y: -(gaze.y - rest.y) * 0.1),
                    bob: motion == .working ? CGFloat(0.035 * sin(min(1, f / 0.65) * .pi)) : 0, face: face)
    }

    // The three dots of bloub's `thinking` state (decor.ts), hopping in turn.
    private static let dotX: [CGFloat] = [-55.7, -1.3, 53.2]
    private static let dotR: CGFloat = 16.5
    /// The dots span about two thirds of the ball; drawn larger so a small mark stays readable.
    private static let dotZoom: CGFloat = 1.35

    private static func hop(_ t: Double, _ i: Int) -> CGFloat {
        let p = (((t / 0.9 - Double(i) * 0.17).truncatingRemainder(dividingBy: 1)) + 1).truncatingRemainder(dividingBy: 1)
        return p < 0.42 ? CGFloat(sin(p / 0.42 * .pi)) : 0
    }

    static func drawSpeaking(_ g: inout GraphicsContext, color: Color, at t: Double) {
        for i in 0..<3 {
            let k = hop(t, i)
            let r = dotR * dotZoom * (1 + 0.08 * k)
            let c = CGPoint(x: dotX[i] * dotZoom, y: 10 - 30 * k)
            g.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)), with: .color(color))
        }
    }

    private static func inside(_ b: [Double], _ x: CGFloat, _ y: CGFloat) -> Bool {
        let n = b.count / 2
        var c = false
        var j = n - 1
        for i in 0..<n {
            let xi = b[i * 2], yi = b[i * 2 + 1], xj = b[j * 2], yj = b[j * 2 + 1]
            if (yi > Double(y)) != (yj > Double(y)) && Double(x) < (xj - xi) * (Double(y) - yi) / (yj - yi) + xi { c.toggle() }
            j = i
        }
        return c
    }

    private static func cell(_ axis: [Double], _ v: Double) -> (Int, Double) {
        let v = min(axis[axis.count - 1], max(axis[0], v))
        let i = min(axis.count - 2, Int(floor((v - axis[0]) / (axis[1] - axis[0]))))
        return (i, (v - axis[i]) / (axis[i + 1] - axis[i]))
    }

    /// The two eyes with the head turned to `gaze`, from the four grid points around it.
    private static func eyes(_ f: Frame, looking gaze: CGPoint) -> [(size: CGSize, transform: CGAffineTransform)] {
        let np = grid.pitch.count
        guard f.eyes.count == 2, np > 1, f.turned.count == grid.yaw.count * np * 16 else { return f.eyes }
        let (yi, yt) = cell(grid.yaw, Double(gaze.x)), (pi, pt) = cell(grid.pitch, Double(gaze.y))
        let node = { (a: Int, b: Int) in (a * np + b) * 16 }
        let n00 = node(yi, pi), n01 = node(yi, pi + 1), n10 = node(yi + 1, pi), n11 = node(yi + 1, pi + 1)
        let g = f.turned
        let v = { (o: Int) -> CGFloat in
            CGFloat((g[n00 + o] * (1 - pt) + g[n01 + o] * pt) * (1 - yt) + (g[n10 + o] * (1 - pt) + g[n11 + o] * pt) * yt)
        }
        return (0..<2).map { e in
            let o = e * 8
            return (CGSize(width: v(o), height: v(o + 1)),
                    CGAffineTransform(a: v(o + 2), b: v(o + 3), c: v(o + 4), d: v(o + 5), tx: v(o + 6), ty: v(o + 7)))
        }
    }

    /// Where each eye goes: `rawEyes`, with the face pulled in by `shift`.
    private static func placeEyes(_ f: Frame, k: CGFloat, gaze: CGPoint, open: CGFloat) -> [(size: CGSize, transform: CGAffineTransform)] {
        let d = f.shifts[k] ?? .zero
        return rawEyes(f, k: k, gaze: gaze, open: open).map { e in
            var t = e.transform
            t.tx += d.x; t.ty += d.y
            return (e.size, t)
        }
    }

    /// Some shapes (the cloud, the drop) can't hold a grown face where it rests: pull the face toward
    /// the body's middle, in tenths, until the resting eyes fit. Worked out once per frame and scale.
    private static func shift(_ f: Frame, k: CGFloat) -> CGPoint {
        let eyes = rawEyes(f, k: k, gaze: rest, open: 1)
        let n = CGFloat(max(1, f.eyes.count)), m = Double(max(1, f.points.count / 2))
        let mid = CGPoint(x: f.eyes.map(\.transform.tx).reduce(0, +) / n / k, y: f.eyes.map(\.transform.ty).reduce(0, +) / n / k)
        let center = CGPoint(x: stride(from: 0, to: f.points.count, by: 2).map { f.points[$0] }.reduce(0, +) / m,
                             y: stride(from: 1, to: f.points.count, by: 2).map { f.points[$0] }.reduce(0, +) / m)
        var d = CGPoint.zero
        for q in 0...10 {
            d = CGPoint(x: (center.x - mid.x) * CGFloat(q) / 10, y: (center.y - mid.y) * CGFloat(q) / 10)
            if fits(f, eyes, shift: d) { break }
        }
        return d
    }

    /// Each eye before the face is pulled in. The whole face grows by `k`, spacing included, around
    /// where the eyes rest, and that spot moves in toward the middle by as much: grown in place the eyes
    /// would run together, grown where they sit they would leave the body. `open` below 1 narrows them.
    private static func rawEyes(_ f: Frame, k: CGFloat, gaze: CGPoint, open: CGFloat) -> [(size: CGSize, transform: CGAffineTransform)] {
        let n = CGFloat(max(1, f.eyes.count))
        let mid = CGPoint(x: f.eyes.map(\.transform.tx).reduce(0, +) / n, y: f.eyes.map(\.transform.ty).reduce(0, +) / n)
        return (gaze == rest ? f.eyes : eyes(f, looking: gaze)).map { eye in
            var t = eye.transform
            t.a *= k; t.b *= k * open; t.c *= k; t.d *= k * open
            t.tx = mid.x / k + (t.tx - mid.x) * k
            t.ty = mid.y / k + (t.ty - mid.y) * k
            return (CGSize(width: eye.size.width * eyeGrowth, height: eye.size.height * eyeGrowth), t)
        }
    }
    /// bloub's capsules, a size up: big enough for the lids' shapes to read in a sidebar row.
    private static let eyeGrowth: CGFloat = 1.1

    /// Both eyes inside the outline with a little body around them.
    private static func fits(_ f: Frame, _ eyes: [(size: CGSize, transform: CGAffineTransform)], shift d: CGPoint = .zero) -> Bool {
        let margin: CGFloat = 7
        return eyes.allSatisfy { e in
            let w = e.size.width / 2 + margin, h = e.size.height / 2 + margin
            return [CGPoint(x: w, y: 0), CGPoint(x: -w, y: 0), CGPoint(x: 0, y: h), CGPoint(x: 0, y: -h)].allSatisfy {
                let p = $0.applying(e.transform)
                return inside(f.points, p.x + d.x, p.y + d.y)
            }
        }
    }

    /// A gaze the eyes can reach without leaving the face: pulled back toward rest as little as needed.
    static func safeGaze(shape: String, face: String, size: CGFloat, _ gaze: CGPoint) -> CGPoint {
        guard let f = frame(shape: shape, face: face) else { return gaze }
        let k = eyeScale(size)
        if fits(f, placeEyes(f, k: k, gaze: gaze, open: 1)) { return gaze }
        let at = { (q: CGFloat) in CGPoint(x: rest.x + q * (gaze.x - rest.x), y: rest.y + q * (gaze.y - rest.y)) }
        var lo: CGFloat = 0, hi: CGFloat = 1
        for _ in 0..<10 {
            let q = (lo + hi) / 2
            if fits(f, placeEyes(f, k: k, gaze: at(q), open: 1)) { lo = q } else { hi = q }
        }
        return at(lo)
    }

    /// One eye's outline: its capsule, stretched by `x.wx` and `x.hy`, with the lids of `x` cut in
    /// (eye-local y runs along its height), then placed by its transform. `other` gives the nose side.
    private static func eyePath(_ e: (size: CGSize, transform: CGAffineTransform), other: (size: CGSize, transform: CGAffineTransform), _ x: Eye) -> Path {
        let w = e.size.width * x.wx, h = e.size.height * x.hy, r = min(w, h) / 2
        let nose: CGFloat = (e.transform.a < 0 ? -1 : 1) * (other.transform.tx > e.transform.tx ? 1 : -1)
        let corners: [(CGFloat, CGFloat, CGFloat)] = [(w / 2 - r, h / 2 - r, 0), (-(w / 2 - r), h / 2 - r, 90),
                                                      (-(w / 2 - r), -(h / 2 - r), 180), (w / 2 - r, -(h / 2 - r), 270)]
        let minGap = h * 0.07
        var path = Path()
        for (cx, cy, a0) in corners {
            for j in 0...8 {
                let t = (a0 + CGFloat(j) * 90 / 8) * .pi / 180
                let px = cx + r * cos(t), py = cy + r * sin(t)
                let u = max(-1, min(1, px / (w / 2)))
                var top = -h / 2 + h * (x.top + x.tilt * nose * u)
                var bot = h / 2 - h * (x.bot + x.arc * (1 - u * u))
                if bot - top < minGap { let m = (top + bot) / 2; top = m - minGap / 2; bot = m + minGap / 2 }
                let p = CGPoint(x: px, y: max(top, min(bot, py))).applying(e.transform)
                if path.isEmpty { path.move(to: p) } else { path.addLine(to: p) }
            }
        }
        path.closeSubpath()
        return path
    }

    /// `hollow` (a subagent, `stroke` wide in ball units): a tint of the color inside, the color as
    /// outline and eyes, the same as the page's `hollow` look.
    static func draw(_ g: inout GraphicsContext, shape: String, face: String, color: Color, eyeScale k: CGFloat,
                     pose: Pose = Pose(), hollow: Bool = false, stroke: CGFloat = 0) {
        guard let f = frame(shape: shape, face: face) else {
            g.fill(Path(ellipseIn: CGRect(x: -100, y: -100, width: 200, height: 200)), with: .color(color))
            return
        }
        g.drawLayer { layer in
            layer.translateBy(x: pose.lean.x, y: pose.lean.y)
            if pose.bob != 0 {  // squash toward the bottom
                layer.translateBy(x: 0, y: 100)
                layer.scaleBy(x: 1 + pose.bob * 0.5, y: 1 - pose.bob)
                layer.translateBy(x: 0, y: -100)
            }
            if hollow {
                layer.fill(f.outline, with: .color(color.opacity(0.22)))
                layer.stroke(f.outline, with: .color(color), lineWidth: stroke)
            } else {
                layer.fill(f.outline, with: .color(color))
            }
            // solid white eyes, not holes: a hole showed whatever was behind the mark
            let eyes = placeEyes(f, k: k, gaze: pose.gaze, open: 0.06 + 0.94 * pose.lid)
            for (i, eye) in eyes.enumerated() {
                let other = eyes.count == 2 ? eyes[1 - i] : eye
                let shape = i < pose.face.count ? pose.face[i] : Eye()
                layer.fill(eyePath(eye, other: other, shape), with: .color(hollow ? color : .white))
            }
        }
    }
}
/// One bloub, `size` points square. A still one redraws only while it settles; a moving one runs at
/// 15 fps while watching and 24 fps while working/speaking, paused while the scene is inactive.
/// A change of motion eases over from where the head was instead of snapping.
struct BloubMark: View {
    @Environment(\.scenePhase) private var scenePhase
    let shape: String
    let face: String
    let color: Color
    let size: CGFloat
    var motion: Bloub.Motion = .still
    /// Whose mark this is (shape/face/color, as the page keys it): the same agent moves in step
    /// wherever it shows, and different agents don't.
    var key: String? = nil
    var hollow = false

    @State private var from: Bloub.Pose?
    @State private var changedAt: Double = -10
    /// A turn just ended: the happy face for a moment.
    @State private var cheering = false

    private static let settle = 0.45
    private var seed: UInt32 { Bloub.seed(key ?? "\(shape)/\(face)") }

    var body: some View {
        let _ = Perf.count("body.BloubMark")
        Group {
            if !motion.moves {
                if scenePhase != .active {
                    canvas(at: Date.timeIntervalSinceReferenceDate)
                } else {
                    TimelineView(StillSchedule(settling: changedAt...(changedAt + (cheering ? Bloub.cheer + 0.4 : Self.settle)))) { ctx in
                        canvas(at: ctx.date.timeIntervalSinceReferenceDate)
                    }
                }
            } else {
                let interval = motion == .watching ? 1.0 / 15.0 : 1.0 / 24.0
                TimelineView(.animation(minimumInterval: interval, paused: scenePhase != .active)) { ctx in
                    canvas(at: ctx.date.timeIntervalSinceReferenceDate)
                }
            }
        }
        .frame(width: size, height: size)
        .onChange(of: motion) { old, new in
            let now = Date.timeIntervalSinceReferenceDate
            from = old == .speaking ? Bloub.Pose() : displayedPose(for: old, at: now)
            changedAt = now
            cheering = (old == .working || old == .speaking) && (new == .still || new == .asking)
        }
    }

    private func displayedPose(for m: Bloub.Motion, at t: Double) -> Bloub.Pose {
        var p = Bloub.pose(m, seed: seed, at: t) { SafeGazes.look(shape: shape, face: face, size: size, $0) }
        if cheering { p.face = Bloub.cheerFace(after: t - changedAt, then: p.face) }
        let q = (t - changedAt) / Self.settle
        if let from, q < 1 { p = from.mixed(to: p, CGFloat(1 - pow(1 - max(0, q), 3))) }
        return p
    }

    private func canvas(at t: Double) -> some View {
        Canvas { g, box in
            let started = Perf.on ? ProcessInfo.processInfo.systemUptime : 0
            defer { if Perf.on { Perf.add("Bloub.draw", (ProcessInfo.processInfo.systemUptime - started) * 1000) } }
            let s = box.width / (Bloub.half * 2)
            g.translateBy(x: box.width / 2, y: box.height / 2)
            g.scaleBy(x: s, y: s)
            if motion == .speaking {
                Bloub.drawSpeaking(&g, color: color, at: t)
                return
            }
            let p = displayedPose(for: motion, at: t)
            Bloub.draw(&g, shape: shape, face: face, color: color, eyeScale: Bloub.eyeScale(size), pose: p,
                       hollow: hollow, stroke: 1.5 / s)
        }
    }
}

extension AppModel {
    /// `text` with every agent's @id as its mark and name, one run that never breaks between them.
    /// `size`: the text's font size as given to `Font.ui(size:)` (the mark takes the same scale).
    func agentText(_ text: String, size: CGFloat, all: Bool = false) -> Text {
        var out = Text(verbatim: "")
        let side = ui(size)
        for run in agentRuns(text, all: all) {
            if let a = run.agent {
                let mark = Text(Image(uiImage: AgentMarkImage.image(a.look, size: side))).baselineOffset(-side * 0.16)
                let name = Text(verbatim: AgentRef.unbroken(a.name))
                out = Text("\(out)\(mark)\u{2060}\u{00A0}\u{2060}\(name)")
            } else {
                out = Text("\(out)\(Text(verbatim: run.text))")
            }
        }
        return out
    }
}

/// An agent's mark at rest as an image, for a mark inside a line of native `Text` (an @id in a
/// preview or a tool row, `AppModel.agentText`). Cached per look, size and screen scale.
@MainActor
enum AgentMarkImage {
    private static var cache: [String: UIImage] = [:]

    static func image(_ look: Look, size: CGFloat) -> UIImage {
        let scale = UITraitCollection.current.displayScale > 0 ? UITraitCollection.current.displayScale : 2
        let key = "\(look.shape)/\(look.face)/\(look.hex)/\(look.hollow)/\(size)/\(scale)"
        if let hit = cache[key] { return hit }
        let view = Canvas { g, box in
            let s = box.width / (Bloub.half * 2)
            g.translateBy(x: box.width / 2, y: box.height / 2)
            g.scaleBy(x: s, y: s)
            Bloub.draw(&g, shape: look.shape, face: look.face, color: look.color, eyeScale: Bloub.eyeScale(size),
                       hollow: look.hollow, stroke: 1.5 / s)
        }
        .frame(width: size, height: size)
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        let image = renderer.uiImage ?? UIImage()
        cache[key] = image
        return image
    }
}

/// `Bloub.safeGaze` remembered. A mark asks for the same two gazes on every frame until its next
/// glance, and each answer is a search of up to eleven fits against the outline: worked out per frame
/// that was nearly all the time a moving mark took on the main thread.
@MainActor
private enum SafeGazes {
    private struct Key: Hashable {
        let shape: String, face: String
        let size: CGFloat, x: CGFloat, y: CGFloat
    }
    private static var known: [Key: CGPoint] = [:]

    static func look(shape: String, face: String, size: CGFloat, _ gaze: CGPoint) -> CGPoint {
        let key = Key(shape: shape, face: face, size: size, x: gaze.x, y: gaze.y)
        if let safe = known[key] { return safe }
        if known.count > 2000 { known.removeAll(keepingCapacity: true) }
        let safe = Bloub.safeGaze(shape: shape, face: face, size: size, gaze)
        known[key] = safe
        return safe
    }
}

/// Frames for a still mark: 30 fps while it settles after a change, else none.
private struct StillSchedule: TimelineSchedule {
    let settling: ClosedRange<Double>

    func entries(from start: Date, mode: TimelineScheduleMode) -> AnyIterator<Date> {
        var t = start.timeIntervalSinceReferenceDate
        var queue: [Double] = [t]
        return AnyIterator {
            if queue.isEmpty {
                if settling.contains(t) || t < settling.lowerBound {
                    let from = max(t, settling.lowerBound)
                    queue = stride(from: from, through: settling.upperBound + 1.0 / 30, by: 1.0 / 30).map { $0 }
                } else {
                    return nil
                }
            }
            let d = queue.removeFirst()
            t = d + 0.0001
            return Date(timeIntervalSinceReferenceDate: d)
        }
    }
}
