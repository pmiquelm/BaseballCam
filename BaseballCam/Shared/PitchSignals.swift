import Foundation

// What the pitch detector reads out of the picture and the sound, ported from Tools/Bench/signals.py and ideas.py.
// Everything here grows as the game goes on and is asked only about what has been seen. The names are the lab's.

/// Which of the detector's versions runs. The names are those of the results page.
enum PitchVersion: String, Codable, CaseIterable, Identifiable {
    case lite = "V4 Lite"
    case full = "V4 Full"
    /// V4 Lite, and PitchNet watching the mound and the plate.
    case video = "V4 Lite + video"

    var id: String { rawValue }
    /// The pitcher's body, times a second.
    var poseRate: Double { self == .full ? 30 : 10 }
    /// The second ball finder, against each pixel's own noise.
    var quietBall: Bool { self == .full }
    var watches: Bool { self == .video }
    /// Its options in Tools/Bench/ideas.py.
    var key: String { self == .full ? "fine+ball2+plate" : "plate" }
    fileprivate var tracks: String { self == .full ? "fine" : "scan" }
    fileprivate var ball: String { self == .full ? "wide" : "scan" }
}

/// One set of learned models (Tools/Bench/idea_models.json).
struct PitchModels {
    var delivery: [PitchModel]          // one per order it was learned in
    var mound: PitchModel               // a delivery as seen a few times a second, for PitcherSearch
    var windup: PitchModel
    var ball: PitchModel
    var flight: [Double]
    var pop: PitchModel
    var plate: PitchModel
    /// What is fused ("delivery+ball+pop") -> its parts.
    var fused: [String: [String: PitchModel]]

    /// clip: a labelled clip's name picks the models learned without it, so that its score is honest.
    init(json: Data, version: PitchVersion, clip: String? = nil) throws {
        struct Bad: LocalizedError { var errorDescription: String? { "The pitch detector's models can't be read." } }
        guard let all = try JSONSerialization.jsonObject(with: json) as? [String: Any], let general = all["all"] as? [String: Any]
        else { throw Bad() }
        let set = clip.flatMap { (all["without"] as? [String: Any])?[$0] as? [String: Any] } ?? general
        func model(_ o: Any?) throws -> PitchModel {
            guard let d = o as? [String: Any], let w = d["w"] as? [Double], let b = d["b"] as? Double else { throw Bad() }
            return PitchModel(w: w, b: b)
        }
        guard let d = set["delivery:" + version.tracks] as? [String: Any], let each = d["each"] as? [Any], each.count == PitchModel.orders,
              let f = (set["ball:" + version.ball] as? [String: Any])?["flight"] as? [Double],
              let fused = set["fused:" + version.key] as? [String: [String: Any]] else { throw Bad() }
        delivery = try each.map(model)
        mound = try model(set["delivery:scan"])
        windup = try model(set["windup:" + version.tracks])
        ball = try model(set["ball:" + version.ball])
        flight = f
        pop = try model(set["pop"])
        plate = try model(set["plate"])
        self.fused = try fused.mapValues { try $0.mapValues(model) }
    }
}

/// What one frame showed, in the frame's own coordinates (top-left, normalised): a line of a pitch scan.
struct PitchFrame {
    var t = 0.0
    var global = false                       // most of the picture changed at once
    var shift = (x: 0.0, y: 0.0)             // the camera's movement since the region was chosen
    var mound: (all: Double, top: Double, bottom: Double)?
    var plate: (all: Double, top: Double, bottom: Double)?
    var balls: [[Double]] = []               // [x, y, area, peak, ...]
    var quietBalls: [[Double]] = []
    var pitcher: [Double]?                   // 15 joints as x, y, confidence
    var bodies: [[Double]] = []              // at the plate, each like pitcher
}

private let grid = 20.0                      // tracks per second

// MARK: - the pitcher

/// The pitcher's poses and the motion around him.
struct PitcherTrack {
    typealias Joint = (x: Double, y: Double, c: Double)

    /// Medians and spreads that say what is ordinary for this pitcher and camera, from what was seen before some second.
    struct Scale {
        var height = 0.05, rootX = 0.0, rootY = 0.0
        var rest = [Double](repeating: 0, count: 9), usual = [Double](repeating: 0.02, count: 3)
        var middle = [Double](repeating: 0, count: 12), spread = [Double](repeating: 1, count: 12)
    }

    /// 12 channels, 20 times a second, from grid step `first` on.
    struct Channels {
        var first: Int
        var v: [[Double]]
        var end: Int { first + v[0].count }

        func cut(_ n: Int) -> Channels { Channels(first: first, v: v.map { Array($0.prefix(max(0, n - first))) }) }

        static let lags = (0..<15).map { -24 + 2 * $0 }       // tenths of a second from the ball's arrival
        func moment(_ t: Double) -> [Double] {
            let ii = Self.lags.map { (lag: Int) -> Int in
                let at: Double = (t + Double(lag) / 10) * grid
                return min(end - 1, max(0, Int(at.rounded(.toNearestOrEven)))) - first
            }
            var out: [Double] = []
            out.reserveCapacity(180)
            for c in v { for i in ii { out.append(c[max(0, i)]) } }
            return out
        }
    }

    let smooth: Bool                         // V4 Full: every pose, each joint the median of three
    private var read: [(t: Double, p: [Joint])] = []
    private(set) var poses: [(t: Double, p: [Joint])] = []
    private var motionAt: [Double] = [], motion: [[Double]] = []
    /// The hips in his heights, wherever a body was read.
    private(set) var roots: [(t: Double, x: Double, y: Double)] = []

    init(smooth: Bool) { self.smooth = smooth }

    mutating func add(_ f: PitchFrame, aspect: Double, height: Double, asTrack: Bool = true) {
        if let m = f.mound, !f.global { motionAt.append(f.t); motion.append([m.all, m.top, m.bottom]) }
        guard let j = f.pitcher else { return }
        let hips = [8, 9, 12].filter { j[3 * $0 + 2] > 0.2 }
        if !hips.isEmpty {
            let n = Double(hips.count)
            var x = 0.0, y = 0.0
            for i in hips { x += j[3 * i]; y += j[3 * i + 1] }
            x = (x / n - f.shift.x) * aspect / height
            y = (y / n - f.shift.y) / height
            roots.append((f.t, PitchMath.round(x, 3), PitchMath.round(y, 3)))
        }
        guard asTrack else { return }
        let p = (0..<15).map { (k: Int) -> Joint in ((j[3 * k] - f.shift.x) * aspect, j[3 * k + 1] - f.shift.y, j[3 * k + 2]) }
        read.append((f.t, p))
        poses.append((f.t, p))
        if smooth, read.count >= 3 {         // the one before now has both neighbours
            let i = read.count - 2, near = [read[i - 1], read[i], read[i + 1]]
            if near.allSatisfy({ abs($0.t - near[1].t) < 0.08 }) {
                poses[poses.count - 2].p = (0..<15).map { k in
                    let q = near.map { $0.p[k] }
                    guard q.allSatisfy({ $0.c > 0.2 }) else { return q[1] }
                    return (q.map { $0.x }.sorted()[1], q.map { $0.y }.sorted()[1], q[1].c)
                }
            }
            if read.count > 8 { read.removeFirst(4) }
        }
    }

    mutating func forget(before t: Double) {
        poses.removeFirst(PitchMath.place(t, in: poses) { $0.t })
        let k = PitchMath.place(t, in: motionAt)
        motionAt.removeFirst(k); motion.removeFirst(k)
        roots.removeFirst(PitchMath.place(t, in: roots) { $0.t })
    }

    var end: Double { max(motionAt.last ?? 0, poses.last?.t ?? 0) }

    func scale(until: Double) -> Scale {
        var s = Scale()
        let old = poses.prefix(PitchMath.place(until, in: poses) { $0.t }).map(\.p)
        var tall: [Double] = []
        for p in old where min(p[11].c, p[14].c, p[1].c) > 0.2 { tall.append((p[11].y + p[14].y) / 2 - p[1].y) }
        let h = PitchMath.median(tall)
        s.height = h == 0 ? 0.05 : h
        s.rootX = PitchMath.median(old.filter { $0[8].c > 0.2 }.map { $0[8].x })
        s.rootY = PitchMath.median(old.filter { $0[8].c > 0.2 }.map { $0[8].y })
        s.rest = points(s, from: -1).map { c in PitchMath.median(c.prefix(PitchMath.place(until, in: c) { $0.t }).map(\.v)) }
        let k = PitchMath.place(until, in: motionAt)
        s.usual = (0..<3).map { q in max(PitchMath.median(motion.prefix(k).map { $0[q] }), 0.02) }
        let n = Int(until * grid), all = channels(s, from: 0, normal: false)
        for (c, v) in all.v.enumerated() {
            let w = v.prefix(n).sorted()
            guard !w.isEmpty else { continue }
            s.middle[c] = w[w.count / 2]
            let a = w[Int(0.1 * Double(w.count))], b = w[Int(0.9 * Double(w.count))]
            s.spread[c] = max((b - a) / 2, 0.02)
        }
        return s
    }

    /// The nine measures of each pose from a time on: [(t, value)] each.
    private func points(_ s: Scale, from: Double) -> [[(t: Double, v: Double)]] {
        var raw = [[(t: Double, v: Double)]](repeating: [], count: 9)
        var before: [(t: Double, p: [Joint])] = []
        let H = s.height
        for (t, p) in poses[PitchMath.place(from, in: poses, { $0.t })...] {
            func ok(_ i: Int...) -> Bool { i.allSatisfy { p[$0].c > 0.2 } }
            func put(_ c: Int, _ v: Double) { raw[c].append((t, max(-3, min(3, v)))) }
            guard ok(1, 8), abs(p[8].x - s.rootX) <= 2.5 * H, abs(p[8].y - s.rootY) <= 1.5 * H else { continue }
            if ok(11, 14) {
                put(0, abs(p[11].y - p[14].y) / H)
                put(2, abs(p[11].x - p[14].x) / H)
            }
            if ok(9, 10, 12, 13) { put(1, min(p[10].y - p[9].y, p[13].y - p[12].y) / H) }
            put(3, (p[8].y - p[1].y) / H)
            put(4, (p[8].y - s.rootY) / H)
            put(5, abs(p[1].x - p[8].x) / H)
            var wrists: [Double] = []
            if ok(4) { wrists.append((p[2].y - p[4].y) / H) }
            if ok(7) { wrists.append((p[5].y - p[7].y) / H) }
            if let a = wrists.max(), let b = wrists.min() { put(6, a); put(7, b) }
            var back: (t: Double, p: [Joint])?
            for q in before where t - q.t > 0 && t - q.t < 0.35 && (back == nil || abs(t - q.t - 0.1) < abs(t - back!.t - 0.1)) { back = q }
            if let q = back {
                var v: [Double] = []
                for i in 0..<15 where p[i].c > 0.2 && q.p[i].c > 0.2 { v.append(hypot(p[i].x - q.p[i].x, p[i].y - q.p[i].y)) }
                if !v.isEmpty { put(8, v.reduce(0, +) / Double(v.count) / (t - q.t) / H) }
            }
            if smooth { before.append((t, p)); if before.count > 6 { before.removeFirst() } } else { before = [(t, p)] }
        }
        return raw
    }

    func channels(_ s: Scale, from first: Int, normal: Bool = true) -> Channels {
        let n = max(0, Int(end * grid) + 1 - first), start = Double(first) / grid
        var out: [[Double]] = []
        for (c, pts) in points(s, from: start - 1).enumerated() {
            var col = [Double](repeating: s.rest[c], count: n), k = 0
            for i in 0..<n {
                let t = Double(first + i) / grid
                while k < pts.count && pts[k].t < t { k += 1 }
                if k > 0, k < pts.count, pts[k].t - pts[k - 1].t <= 0.6 {
                    let a = pts[k - 1], b = pts[k]
                    let part: Double = b.t > a.t ? (t - a.t) / (b.t - a.t) : 0
                    col[i] = a.v + part * (b.v - a.v)
                }
            }
            out.append(col)
        }
        for q in 0..<3 {
            var col = [Double](repeating: 0, count: n), k = PitchMath.place(start - 0.5 / grid, in: motionAt)
            for i in 0..<n {
                let t = Double(first + i) / grid
                while k < motionAt.count && motionAt[k] < t - 0.5 / grid { k += 1 }
                var j = k, sum = 0.0
                while j < motionAt.count && motionAt[j] < t + 0.5 / grid + 1e-6 { sum += motion[j][q]; j += 1 }
                let mean: Double = j > k ? sum / Double(j - k) : s.usual[q]
                col[i] = log2(mean / s.usual[q] + 0.3)
            }
            out.append(col)
        }
        for c in 0..<12 {
            for i in 0..<n {
                let v = PitchMath.round(out[c][i], 3)
                out[c][i] = normal ? max(-4, min(4, (v - s.middle[c]) / s.spread[c])) : v
            }
        }
        return Channels(first: first, v: out)
    }

    /// The share of the time until some second that a body could be read.
    func share(_ s: Scale, until: Double) -> Double {
        let pts = points(s, from: -1)[4], n = min(Int(until * grid), Int(end * grid) + 1)
        guard n > 0 else { return 0 }
        var k = 0, there = 0
        for i in 0..<n {
            let t = Double(i) / grid
            while k < pts.count && pts[k].t < t { k += 1 }
            if k > 0, k < pts.count, pts[k].t - pts[k - 1].t <= 0.6 { there += 1 }
        }
        return Double(there) / Double(n)
    }

    // MARK: where he stands

    struct Rubber { var x: Double, y: Double, rate: Double }

    private func standing(_ t: Double, rate: Double) -> (x: Double, y: Double)? {
        let lo = PitchMath.place(t - 2.2, in: roots) { $0.t }, hi = PitchMath.place(t - 1.0, in: roots) { $0.t }
        if Double(hi - lo) < 0.25 * 1.2 * rate || hi <= lo { return nil }
        return (PitchMath.median(roots[lo..<hi].map(\.x)), PitchMath.median(roots[lo..<hi].map(\.y)))
    }

    /// Where the pitcher stands before his clearest deliveries: he always starts from the same few inches.
    func rubber(until: Double, _ deliveries: [PitchEvent]) -> Rubber? {
        let at = roots.prefix(PitchMath.place(until, in: roots, after: true) { $0.t })
        guard at.count >= 50 else { return nil }
        let gaps = zip(at, at.dropFirst()).map { $1.t - $0.t }.sorted()
        let rate = 1 / max(0.02, gaps[gaps.count / 2])
        // `standing` must not see past `until`; deliveries end before it, and it looks at least 1 s back.
        let w = PitchMath.best(deliveries.map(\.score)).prefix(20).compactMap { standing(deliveries[$0].t, rate: rate) }
        guard w.count >= 3 else { return nil }
        return Rubber(x: PitchMath.median(w.map(\.x)), y: PitchMath.median(w.map(\.y)), rate: rate)
    }

    /// 1 = set on the usual spot before t, -1 = somewhere else, 0 = not seen.
    func onRubber(_ r: Rubber?, _ t: Double) -> Int {
        guard let r, let w = standing(t, rate: r.rate) else { return 0 }
        return abs(w.x - r.x) < 0.35 && abs(w.y - r.y) < 0.35 ? 1 : -1
    }
}

/// Something that looks like a pitch at time t. done: when all it is judged by has been seen.
struct PitchEvent { var t: Double, score: Double, done: Double }

// MARK: - the plate

/// Motion at the plate, and what the bodies there do.
struct PlateTrack {
    struct Scale {
        var ordinary = [Double](repeating: 0, count: 6), middle = [Double](repeating: 0, count: 6), spread = [Double](repeating: 1, count: 6)
        var low = 0.0, high = 1.0
    }

    /// How much each moment looks like a pitch arriving, from grid step `first` on.
    struct Curve {
        var first = 0
        var v: [Double] = []

        func at(_ t: Double, upTo: Double? = nil) -> Double {
            let i = Int((t * grid).rounded(.toNearestOrEven))
            var hi = i + 7
            if let u = upTo { hi = max(0, min(hi, Int((u - 1.35) * grid) + 1)) }
            let a = max(0, max(0, i - 6) - first), b = min(v.count, hi - first)
            return a < b ? v[a..<b].max()! : 0
        }
    }

    private var raw = [[(t: Double, v: Double)]](repeating: [], count: 6)
    private var last: (t: Double, bodies: [[PitcherTrack.Joint]])?

    mutating func add(_ f: PitchFrame, aspect: Double, height: Double) {
        if let p = f.plate, !f.global { for (k, v) in [p.all, p.top, p.bottom].enumerated() { raw[k].append((f.t, v)) } }
        guard !f.bodies.isEmpty else { return }
        let now = f.bodies.map { b in
            (0..<15).map { (k: Int) -> PitcherTrack.Joint in
                let x: Double = (b[3 * k] - f.shift.x) * aspect / height, y: Double = (b[3 * k + 1] - f.shift.y) / height
                return (x, y, b[3 * k + 2])
            }
        }
        if let h = now.filter({ $0[8].c > 0.2 }).map({ $0[8].y }).max() { raw[5].append((f.t, h)) }
        if let last, f.t - last.t > 0, f.t - last.t < 0.25 {
            let dt = f.t - last.t
            var wrist: [Double] = [], body: [Double] = []
            for b in now {
                var best: (d: Double, q: [PitcherTrack.Joint])?
                for q in last.bodies {
                    var m: [Double] = []
                    for i in 0..<15 where b[i].c > 0.2 && q[i].c > 0.2 { m.append(hypot(b[i].x - q[i].x, b[i].y - q[i].y)) }
                    let d = m.reduce(0, +) / Double(max(1, m.count))
                    if m.count >= 5, best == nil || d < best!.d { best = (d, q) }
                }
                if let best, best.d < 1.5 {
                    body.append(best.d / dt)
                    for i in [4, 7] where b[i].c > 0.3 && best.q[i].c > 0.3 { wrist.append(hypot(b[i].x - best.q[i].x, b[i].y - best.q[i].y) / dt) }
                }
            }
            if !body.isEmpty { raw[4].append((f.t, body.reduce(0, +) / Double(body.count))) }
            if let w = wrist.max() { raw[3].append((f.t, w)) }
        }
        last = (f.t, now)
    }

    mutating func forget(before t: Double) {
        for k in 0..<6 { raw[k].removeFirst(PitchMath.place(t, in: raw[k]) { $0.t }) }
    }

    private func columns(_ s: Scale, from first: Int) -> [[Double]] {
        let n = max(0, Int((raw.compactMap { $0.last?.t }.max() ?? 0) * grid) + 1 - first)
        return (0..<6).map { k in
            let r = raw[k], half = k < 3 ? 0.05 : 0.1, mid = s.ordinary[k]
            var a = PitchMath.place(Double(first) / grid - half, in: r) { $0.t }
            return (0..<n).map { i in
                let t = Double(first + i) / grid
                while a < r.count && r[a].t < t - half { a += 1 }
                var b = a, sum = 0.0
                while b < r.count && r[b].t <= t + half { sum += r[b].v; b += 1 }
                let v = b > a ? sum / Double(b - a) : mid
                return k == 5 ? v : log2(v / max(mid, 0.02) + 0.15)
            }
        }
    }

    private func likeness(_ s: Scale, _ model: PitchModel, from first: Int) -> [Double] {
        let start = max(0, first - 40)
        var cols = columns(s, from: start)
        for k in 0..<6 {
            for i in cols[k].indices {
                let v: Double = (cols[k][i] - s.middle[k]) / s.spread[k]
                cols[k][i] = PitchMath.round(max(-4, min(4, v)), 3)
            }
        }
        let n = cols[0].count
        return (max(0, first - start)..<max(first - start, n)).map { i in
            var x: [Double] = []
            x.reserveCapacity(102)
            for c in cols { for g in stride(from: -40, through: 24, by: 4) { x.append(c[max(0, min(n - 1, i + g))]) } }
            return model.score(x)
        }
    }

    func scale(until: Double, _ model: PitchModel) -> Scale {
        var s = Scale()
        for k in 0..<6 { s.ordinary[k] = PitchMath.median(raw[k].prefix(PitchMath.place(until, in: raw[k]) { $0.t }).map(\.v)) }
        let n = max(1, Int(until * grid))
        for (k, c) in columns(s, from: 0).enumerated() {
            let w = c.prefix(n).sorted()
            guard !w.isEmpty else { return s }
            s.middle[k] = w[w.count / 2]
            let a = w[Int(0.1 * Double(w.count))], b = w[Int(0.9 * Double(w.count))]
            s.spread[k] = max((b - a) / 2, 0.05)
        }
        let c = likeness(s, model, from: 0).prefix(n).sorted()
        s.low = c[c.count / 2]
        s.high = c[Int(0.97 * Double(c.count))]
        return s
    }

    func curve(_ s: Scale, _ model: PitchModel, from first: Int) -> Curve {
        Curve(first: first, v: likeness(s, model, from: first).map { ($0 - s.low) / max(s.high - s.low, 1e-6) })
    }
}

// MARK: - the ball

/// Smooth falling paths of ball candidates that begin near the pitcher's hand.
struct BallPaths {
    struct Path {
        var t0 = 0.0, t1 = 0.0, x = 0.0, y = 0.0, side = 0.0, fall = 0.0, v0 = 0.0, v1 = 0.0, ay = 0.0, rx = 0.0, ry = 0.0
        var fill = 0.0, grow = 0.0, peak = 0.0

        /// What says if it is a ball.
        var features: [Double] {
            func lim(_ v: Double, _ a: Double, _ z: Double) -> Double { max(a, min(z, v)) }
            let v: Double = lim(v0, -5, 15)
            var f: [Double] = [min(t1 - t0, 0.6), abs(x), x * x, y, y * y]
            f += [min(fall, 6), min(abs(side), 4), lim(ay, -10, 30), v, v * v / 10] as [Double]
            f += [min(v1, 30), min(rx, 0.1) * 10, min(ry, 0.2) * 10] as [Double]
            f += [fill, log(max(grow, 0.05)), log(max(peak, 1))] as [Double]
            return f
        }

        /// When it reaches the plate.
        func arrival(_ flight: [Double]) -> Double {
            let v: Double = max(-5, min(v0, 15)) / 10
            let after: Double = flight[0] + flight[1] * y + flight[2] * (t1 - t0) + flight[3] * v
            return t0 + after
        }
    }

    private struct Spot { var x: Double, y: Double, area: Double, peak: Double, used = false }

    let aspect: Double, height: Double, centre: (x: Double, y: Double), unit: Double, fast: Bool
    private var frames: [(t: Double, spots: [Spot])] = []
    /// In the order the lab finds them. Shorter ones than 0.17 s are mostly noise that happens to line up, and left out.
    private(set) var paths: [Path] = []

    init(mound: CGRect, aspect: Double, height: Double, fps: Double) {
        self.aspect = aspect; self.height = height
        let x: Double = (Double(mound.minX) + Double(mound.width) / 2) * aspect / height
        let y: Double = (Double(mound.minY) + Double(mound.height) / 2) / height
        centre = (x, y)
        unit = 60 / fps; fast = fps > 40
    }

    mutating func add(_ t: Double, _ balls: [[Double]], _ shift: (x: Double, y: Double), global: Bool) {
        frames.append((t, global ? [] : balls.map {
            (b: [Double]) -> Spot in
            let x: Double = (b[0] - shift.x) * aspect / height - centre.x, y: Double = (b[1] - shift.y) / height - centre.y
            return Spot(x: x, y: y, area: b[2], peak: b[3])
        }))
        link(last: false)
    }

    /// No more frames come.
    mutating func finish() { link(last: true) }

    mutating func forget(before t: Double) { paths.removeAll { $0.t1 < t } }

    /// Follows every pair of candidates from the oldest frame on, as far as the frames go. A path that may still grow
    /// waits, and with it everything after it, so that the order doesn't matter to what is found.
    private mutating func link(last: Bool) {
        let miss = fast ? 2 : 1, least = fast ? 7 : 5
        var i = 0
        frame: while i < frames.count - 6 {
            var found: [Path] = [], used: [(Int, Int)] = []
            var mark = Set<Int>()                      // used in this frame's own paths: frame * 64 + spot
            for a in frames[i].spots.indices {
                let p = frames[i].spots[a]
                guard abs(p.x) <= 2.2, p.y > -1.2, p.y < 2.5 else { continue }
                for j in fast ? [i + 1, i + 2] : [i + 1] {
                    for b in frames[j].spots.indices {
                        let q = frames[j].spots[b]
                        var el = Double(j - i) * unit                       // in 1/60 s
                        var vx = (q.x - p.x) / el, vy = (q.y - p.y) / el
                        let v = hypot(vx, vy)
                        if !(v >= 0.012 && v <= 0.45) || vy < -0.06 { continue }
                        if (p.used || mark.contains(i * 64 + a)) && (q.used || mark.contains(j * 64 + b)) { continue }
                        var tr = [(i, a), (j, b)], k = j, gap = 0
                        while gap <= miss {
                            guard k + 1 < frames.count else {
                                if last { break }
                                break frame
                            }
                            k += 1
                            let (l, s) = tr[tr.count - 1], from = frames[l].spots[s]
                            el = Double(k - l) * unit
                            let px = from.x + vx * el, py = from.y + vy * el
                            var gate = 0.045 + 0.30 * hypot(vx, vy) * el, best = -1
                            for (c, z) in frames[k].spots.enumerated() {
                                let d = hypot(z.x - px, z.y - py)
                                if d < gate { gate = d; best = c }
                            }
                            if best < 0 { gap += 1; continue }
                            gap = 0
                            tr.append((k, best))
                            let (l4, s4) = tr[max(0, tr.count - 4)], old = frames[l4].spots[s4], new = frames[k].spots[best]
                            el = Double(k - l4) * unit
                            vx = (new.x - old.x) / el; vy = (new.y - old.y) / el
                        }
                        guard tr.count >= least else { continue }
                        used += tr
                        for (f, s) in tr { mark.insert(f * 64 + s) }
                        if let path = path(tr) { found.append(path) }
                    }
                }
            }
            for (f, s) in used { frames[f].spots[s].used = true }
            paths += found
            i += 1
        }
        frames.removeFirst(min(i, frames.count))
    }

    private func path(_ tr: [(Int, Int)]) -> Path? {
        let ts = tr.map { frames[$0.0].t }, ps = tr.map { frames[$0.0].spots[$0.1] }, xs = ps.map(\.x), ys = ps.map(\.y)
        let dur = ts.last! - ts[0], fall = ys.last! - ys[0]
        guard fall >= 0.4, dur >= 0.1, let qx = PitchMath.parabola(ts, xs), let qy = PitchMath.parabola(ts, ys) else { return nil }
        func r(_ v: Double) -> Double { PitchMath.round(v, 4) }
        var p = Path()
        p.t0 = r(ts[0]); p.t1 = r(ts.last!)
        p.x = r(xs[0]); p.y = r(ys[0])
        p.side = r(xs.last! - xs[0]); p.fall = r(fall)
        p.v0 = r(qy.b - qy.c * dur); p.v1 = r(qy.b + qy.c * dur); p.ay = r(qy.c)
        p.rx = r(qx.error); p.ry = r(qy.error)
        p.fill = r(Double(tr.count) / Double(tr.last!.0 - tr[0].0 + 1))
        let early = PitchMath.median(ps.prefix(4).map(\.area)), late = PitchMath.median(ps.suffix(4).map(\.area))
        p.grow = r(late / max(1, early))
        p.peak = r(PitchMath.median(ps.map(\.peak)))
        return p.t1 - p.t0 >= 0.17 ? p : nil
    }
}

// MARK: - the sound

/// Sharp sounds, and what each sounds like against the half second before it. Takes 16 kHz mono samples and the
/// loudness of the band where mitts and bats are (1-6 kHz), a number per 10 ms.
struct PitchEars {
    static let rate = 16000.0
    private var pcm: [Int16] = [], pcmFrom = 0           // samples; the first is sample number pcmFrom
    private var env: [Float] = [], bg: [Float] = []
    private var next = 2, waiting: [(t: Double, prom: Double)] = []
    private(set) var sounds: [(t: Double, x: [Double])] = []
    private(set) var loudest: Float = 0

    mutating func add(samples: [Int16]) { pcm += samples }

    mutating func add(loudness: [Float]) {
        env += loudness
        loudest = max(loudest, loudness.max() ?? 0)
    }

    /// Finds what can be known by now.
    mutating func listen(last: Bool = false) {
        while bg.count < env.count {                     // the median of the second around, every 0.25 s
            let c = bg.count
            guard last || env.count >= c + 100 else { break }
            let w = env[max(0, c - 100)..<min(env.count, c + 100)].sorted()
            bg += [Float](repeating: w[w.count / 2], count: min(env.count - c, 25))
        }
        while next < env.count - 25, next + 3 < bg.count || last, last || next + 29 < env.count {
            let i = next
            next += 1
            guard env[i] - env[i - 2] >= 4.5 else { continue }
            var p = i
            for k in i..<min(env.count, i + 4) where env[k] > env[p] { p = k }
            let prom = Double(env[p]) - Double(bg[p])
            if prom >= 8, env[p] - env[p..<min(env.count, p + 25)].min()! >= 6 {
                waiting.append((Double(i) / 100, prom))
                next = p + 25
            }
        }
        while let w = waiting.first, last || (Int(w.t * 100) + 150 <= env.count && Int(w.t * Self.rate) + 5600 <= pcmFrom + pcm.count) {
            waiting.removeFirst()
            sounds.append((w.t, features(w.t, w.prom)))
        }
        // The next sound begins no earlier than `next`, and looks 0.6 s back.
        let keep = Int(min(waiting.first?.t ?? .infinity, Double(next) / 100) * Self.rate) - 16000
        if keep - pcmFrom > 160_000 { pcm.removeFirst(keep - pcmFrom); pcmFrom = keep }
    }

    mutating func forget(before t: Double) { sounds.removeAll { $0.t < t } }

    private static let edges = [4, 7, 11, 16, 23, 32, 45, 62, 85, 115, 160, 220]
    private static let angles: [Double] = (0..<512).map { 2 * Double.pi * Double($0) / 512 }
    private static let hann: [Double] = angles.map { 0.5 - 0.5 * cos($0) }
    private static let turns: [(Double, Double)] = angles.prefix(256).map { (cos($0), -sin($0)) }

    private func bands(_ at: Int) -> [Double] {
        let i = at - pcmFrom
        guard at >= 0, i >= 0, i + 512 <= pcm.count else { return [Double](repeating: 0, count: 11) }
        var re = [Double](repeating: 0, count: 512), im = re
        for k in 0..<512 { re[Int(UInt16(k).reversed9)] = Double(pcm[i + k]) * Self.hann[k] }
        var half = 1
        while half < 512 {
            let step = 256 / half
            for s in stride(from: 0, to: 512, by: 2 * half) {
                for k in 0..<half {
                    let (c, d) = Self.turns[k * step], a = s + k, b = a + half
                    let x = re[b] * c - im[b] * d, y = re[b] * d + im[b] * c
                    re[b] = re[a] - x; im[b] = im[a] - y
                    re[a] += x; im[a] += y
                }
            }
            half *= 2
        }
        return zip(Self.edges, Self.edges.dropFirst()).map { (a: Int, b: Int) -> Double in
            var power = 0.0
            for k in a..<b { power += re[k] * re[k] + im[k] * im[k] }
            return 10 * log10(power / Double(b - a) + 1)
        }
    }

    private func features(_ t: Double, _ prom: Double) -> [Double] {
        let i = Int(t * Self.rate)
        let gaps: [Double] = [0.5, 0.35, 0.2, 0.1]
        let early: [[Double]] = gaps.map { bands(i - Int($0 * Self.rate)) }
        let before: [Double] = (0..<11).map { b in early.map { $0[b] }.sorted()[1] }
        let after0: [Double] = [-0.016, 0, 0.016, 0.032, 0.064, 0.12, 0.2, 0.3]
        let fr: [[Double]] = after0.map { bands(i + Int($0 * Self.rate) - 64) }
        var x: [Double] = []
        for f in fr[1..<7] { for b in 0..<11 { x.append(f[b] - before[b]) } }
        let tot = fr.map { $0.reduce(0, +) / 11 }
        var k = 1
        for j in 2...3 where tot[j] > tot[k] { k = j }
        let top: [Double] = (0..<11).map { fr[k][$0] - before[$0] }, mean: Double = top.reduce(0, +) / 11
        x += top.map { $0 - mean }
        let e = Int(t * 100), rest = Double(bg[e])
        let quiet = e >= 6 ? env[max(0, e - 150)..<max(1, e - 5)].max()! : env[0]
        let after = e + 30 < env.count ? env[(e + 30)..<min(env.count, e + 150)].max()! : bg[e]
        x += [tot[k] - tot[0], tot[k] - tot[5], tot[k] - tot[7]] as [Double]
        x += [prom, max(0, Double(quiet) - rest), Double(after) - rest] as [Double]
        return x.map { PitchMath.round($0, 1) }
    }
}

private extension UInt16 {
    /// The lowest 9 bits, turned around: where the FFT wants a sample.
    var reversed9: UInt16 {
        var v = self, r: UInt16 = 0
        for _ in 0..<9 { r = r << 1 | v & 1; v >>= 1 }
        return r
    }
}

// MARK: - is a pitch possible

/// From the first analysis: a pitch is possible while two of the umpire, the batter at the plate and the catcher are there.
struct PlateCrowd {
    private var at: [Double] = [], sums: [[Int]] = [[0, 0, 0]], there: [Bool] = []

    mutating func add(_ t: Double, umpire: Bool, batter: Bool, catcher: Bool) {
        at.append(t)
        sums.append(zip(sums.last!, [umpire, batter, catcher]).map { $0 + ($1 ? 1 : 0) })
        let i = at.count - 1, lo = PitchMath.place(t - 2, in: at)
        let share: [Double] = (0..<3).map { Double(sums[i + 1][$0] - sums[lo][$0]) / Double(i + 1 - lo) }
        there.append(share.filter { $0 >= 0.2 }.count >= 2)
    }

    /// How often umpire, batter and catcher were seen in the 3 s until 1 s after t. For the lab.
    func share(_ t: Double) -> [Double] {
        let a = PitchMath.place(t - 2, in: at), b = PitchMath.place(t + 1, in: at, after: true)
        return (0..<3).map { a < b ? Double(sums[b][$0] - sums[a][$0]) / Double(b - a) : -1 }
    }

    /// Judged by what was seen until upTo. True where the analysis can't judge the clip.
    func possible(_ t: Double, upTo: Double) -> Bool {
        let k = PitchMath.place(upTo, in: at, after: true)
        if k == 0 || Double(sums[k].sorted()[1]) < 0.05 * Double(k) { return true }
        let a = PitchMath.place(t - 1, in: at), b = PitchMath.place(min(upTo, t + 2), in: at, after: true)
        return a < b && there[a..<b].contains(true)
    }
}
