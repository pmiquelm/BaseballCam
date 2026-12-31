import CoreGraphics
import Foundation

// The live pitch detector's decisions, ported from Tools/Bench/live.py: what the game has shown so far teaches the models at
// set times, and every pitch is called about 2.2 s after its ball reached the plate. A call is never taken back.
// It takes readings (PitchFrame, sound, who is at the plate), not pictures, so it runs the same on a phone, on a Mac and on
// the lab's saved readings.

struct PitchCall: Codable, Equatable {
    var t: Double            // s: when the ball reached the plate
    var said: Double         // s: when everything it needs had been seen
    var score: Double        // 0-1
    var why: String
}

/// A part of the picture being read for pitches, and all that was read there. Frames carry the game's time; inside, everything counts from
/// `zero`, when the place was first looked at, so that what is ordinary there is measured over the time it was seen.
final class PitchView {
    let mound: CGRect, height: Double, aspect: Double, fps: Double, zero: Double
    fileprivate var pitcher: PitcherTrack
    fileprivate var plate = PlateTrack()
    fileprivate var balls: BallPaths
    fileprivate var quiet: BallPaths?
    private let thirdPoses: Bool
    private var seen = 0

    /// thirdPoses: the poses come 30 times a second and only every third is followed (the lab's readings, for V4 Lite).
    init(version: PitchVersion, mound: CGRect, height: Double, size: CGSize, fps: Double, thirdPoses: Bool = false, zero: Double = 0) {
        self.zero = zero
        self.mound = mound; self.height = height; self.fps = fps; self.thirdPoses = thirdPoses
        aspect = Double(size.width / size.height)
        pitcher = PitcherTrack(smooth: version == .full)
        balls = BallPaths(mound: mound, aspect: aspect, height: height, fps: fps)
        quiet = version.quietBall ? balls : nil
    }

    /// Frames must come in order.
    func add(_ f: PitchFrame) {
        add(bodies: f)
        var f = f
        f.t -= zero
        balls.add(f.t, f.balls, f.shift, global: f.global)
        quiet?.add(f.t, f.quietBalls, f.shift, global: f.global)
    }

    /// Only what isn't about the ball: bodies may be read later than the rest of their frame.
    /// followed: from the search, which looks a few times a second: every pose counts.
    func add(bodies f: PitchFrame, followed: Bool = false) {
        var f = f
        f.t -= zero
        if followed { pitcher.add(f, aspect: aspect, height: height); return }
        if f.pitcher != nil { seen += 1 }
        pitcher.add(f, aspect: aspect, height: height, asTrack: !thirdPoses || seen % 3 == 0)
        plate.add(f, aspect: aspect, height: height)
    }

    func finish() { balls.finish(); quiet?.finish() }

    fileprivate func forget(before t: Double) {
        let t = t - zero
        pitcher.forget(before: t); plate.forget(before: t); balls.forget(before: t); quiet?.forget(before: t)
    }
}

final class PitchDetector {
    static let decide = 2.2, look = 0.6
    /// Seconds from one call to the next. Sooner, from 2.5 s on, only a moment that scores `over` more than the last call.
    static var gap = 7.5, over = 0.5
    /// The video model's lowest word that counts.
    static var floor = -8.0
    /// The lowest score that is a call: 0 = as likely as not.
    var least = 0.5
    /// When it learns again from everything before. After 10 minutes it knows the pitcher and the camera.
    static let learn: [Double] = [20, 40, 60, 90] + (2...10).map { Double($0) * 60 }
    /// What happens when another place is chosen. The lab tries others.
    struct Rule {
        /// s: a view says nothing until it has been seen this long; what is ordinary there isn't known before.
        var wait = 10.0
        /// It begins with what was read there before it was chosen.
        var history = true
    }
    static var rule = Rule()
    /// The video model calls by itself.
    static var videoOnly = false

    let version: PitchVersion
    private let models: PitchModels
    private var ears = PitchEars(), crowd = PlateCrowd(), hasSound = false
    private var view: PitchView?
    private var marks: [(t: Double, view: PitchView)] = []           // still to be learned at
    private var lessons: [Lesson] = []
    private var decided = -Double.infinity
    private(set) var calls: [PitchCall] = []
    private var lastScore = 0.0
    /// Seconds each lesson took, for the speed test.
    private(set) var lessonTimes: [(t: Double, took: Double)] = []

    /// Every sharp sound so far.
    var sounds: [(t: Double, x: [Double])] { ears.sounds }

    init(version: PitchVersion, models: PitchModels) { self.version = version; self.models = models }

    // MARK: the video model

    /// How PitchNet's word and the other signals' are weighed, learned on clips neither of them knew.
    struct Mix: Codable {
        var both = [0.0, 1.0, 0.0]       // 1, the other signals' score, the network's
        var alone = [-99.0, 0.0]         // 1, the network's, where nothing else speaks
        var only: [Double]?              // 1, the network's, when it calls by itself
    }
    var mix = Mix()
    private var watches = false, curve: [(t: Double, v: Double)] = []
    /// For the lab: every moment considered, [second, the signals' score, the network's].
    var keepsAll = false
    private(set) var judged: [[Double]] = []

    /// What the network says about second t. In order of time.
    func add(watched t: Double, _ v: Double) {
        watches = true
        curve.append((t, v))
        if curve.count > 1200 { curve.removeFirst(600) }
    }

    private func mixed(_ all: [Candidate], from: Double, to: Double) -> [Candidate] {
        var out: [Candidate] = []
        func said(_ t: Double) -> Double? { curve.lazy.filter { abs($0.t - t) <= 0.34 }.map(\.v).max() }
        func weigh(_ s: Double, _ n: Double?) -> Double {
            guard let n else { return s }
            return mix.both[0] + mix.both[1] * max(-6, min(6, s)) + mix.both[2] * max(Self.floor, min(4, n))
        }
        for c in all {
            let n = said(c.t)
            out.append(Candidate(t: c.t, score: weigh(c.score, n), early: c.early == -9 ? -9 : weigh(c.early, n), why: c.why, fused: c.score, net: n))
        }
        for i in curve.indices where curve[i].t > from && i > 0 && i + 1 < curve.count {
            let c = curve[i]
            guard c.v > curve[i - 1].v, c.v >= curve[i + 1].v, said(c.t) == c.v, !all.contains(where: { abs($0.t - c.t) < 0.5 }) else { continue }
            let k = Self.videoOnly ? mix.only ?? mix.alone : mix.alone, s = k[0] + k[1] * c.v
            out.append(Candidate(t: c.t, score: s, early: s, why: String(format: "video %.1f", c.v), fused: -99, net: c.v))
        }
        return out
    }

    /// From second t on, the pitcher and the plate are read here. Called with t not before the last step.
    func use(_ v: PitchView, from t: Double) {
        view = v
        marks.removeAll { $0.t >= t }
        marks.append((t, v))
        // A place chosen late in the game is learned for 10 minutes too.
        let late = stride(from: 660.0, through: v.zero + 600, by: 60), ready = v.zero + Self.rule.wait
        marks += Set(Self.learn + late + [ready]).filter { $0 > t }.sorted().map { ($0, v) }
    }

    func add(samples: [Int16], loudness: [Float]) {
        hasSound = true
        ears.add(samples: samples)
        ears.add(loudness: loudness)
    }

    func add(_ t: Double, umpire: Bool, batter: Bool, catcher: Bool) { crowd.add(t, umpire: umpire, batter: batter, catcher: catcher) }

    /// Everything up to `now` has been added: learns if it's time, and returns the new calls.
    @discardableResult
    func step(_ now: Double, last: Bool = false) -> [PitchCall] {
        ears.listen(last: last)
        if last { view?.finish() }
        while let m = marks.first, m.t + Self.decide <= now {
            marks.removeFirst()
            let began = ProcessInfo.processInfo.systemUptime
            let l = Lesson(self, m.view, at: m.t, now: now)
            for i in lessons.indices where lessons[i].end == .infinity { lessons[i].end = m.t - lessons[i].zero }
            if let l { lessons.append(l) }
            lessonTimes.append((m.t, ProcessInfo.processInfo.systemUptime - began))
        }
        // A call may be beaten by a better moment up to `look` later, which the next lesson judges.
        let sure = last ? .infinity : min(now - Self.decide, (marks.first?.t ?? .infinity) - Self.look)
        guard sure > decided else { return [] }
        var all: [Candidate] = []
        for i in lessons.indices { all += lessons[i].candidates(self, now: now, since: max(0, decided - 1), last: last) }
        if watches { all = mixed(Self.videoOnly ? [] : all, from: decided - 1, to: now) }
        all.sort { $0.t < $1.t }
        if keepsAll { for c in all where c.t > decided && c.t <= sure { judged.append([c.t, c.fused, c.net ?? -99] + crowd.share(c.t)) } }
        var new: [PitchCall] = []
        for (i, c) in all.enumerated() where c.t > decided && c.t <= sure {
            if c.score <= least || (calls.last.map { c.t - $0.t < Self.gap && (c.t - $0.t < 2.5 || c.score < lastScore + Self.over) } ?? false) { continue }
            if all[(i + 1)...].contains(where: { $0.t <= c.t + Self.look && $0.early > c.score }) { continue }
            let call = PitchCall(t: PitchMath.round(c.t, 2), said: PitchMath.round(c.t + Self.decide, 2),
                                 score: PitchMath.round(PitchMath.sigmoid(c.score), 2), why: c.why)
            calls.append(call)
            lastScore = c.score
            new.append(call)
        }
        decided = sure
        lessons.removeAll { $0.end + $0.zero + 4 < decided }
        if marks.isEmpty, now > (Self.learn.last ?? 0) + 60, Int(now) % 30 == 0 {       // nothing more to learn from what's old
            view?.forget(before: now - 60)
            ears.forget(before: now - 60)
        }
        return new
    }

    fileprivate struct Candidate { var t: Double, score: Double, early: Double, why: String, fused = 0.0, net: Double? = nil }

    fileprivate func possible(_ t: Double, upTo: Double? = nil) -> Bool { crowd.possible(t, upTo: upTo ?? t + Self.decide) }
}

// MARK: - what the game taught until some second

private let grid = 20.0

/// The detector as it judges from one learning moment to the next.
private struct Lesson {
    let start: Double, zero: Double                  // times in here count from the view's zero
    var end = Double.infinity
    private let view: PitchView
    private var delivery: PitchModel, ball: PitchModel, pop: PitchModel
    private let plateModel: PitchModel, flight: [Double], fused: [String: [String: PitchModel]], use: String, hears: Bool
    private let track: PitcherTrack.Scale, plate: PlateTrack.Scale
    private var low = 0.0, wide = 1.0, clear = false
    private var peaks: [(v: Double, i: Int)] = [], next = 0             // of the delivery's curve
    private var delay = 0.0, trustBall = 0.0, trustPop = 0.0, rubber: PitcherTrack.Rubber?

    private struct Signals { var delivery: [PitchEvent], ball: [PitchEvent], pop: [PitchEvent] }

    /// now: when it is learned; what is judged later was seen by then too.
    init?(_ d: PitchDetector, _ view: PitchView, at second: Double, now: Double) {
        zero = view.zero
        let past = second - zero, now = now - zero, zero = zero
        guard past >= PitchDetector.rule.wait else { return nil }
        let m = d.modelsForLesson
        start = past
        self.view = view
        track = view.pitcher.scale(until: past)
        plate = view.plate.scale(until: past, m.plate)
        plateModel = m.plate; flight = m.flight; ball = m.ball; pop = m.pop; fused = m.fused
        hears = d.hears
        use = hears ? "delivery+ball+pop" : "delivery+ball"
        let all = view.pitcher.channels(track, from: 0)
        guard all.end > 0 else { return nil }
        let cut = all.cut(Int(past * grid))
        guard cut.end > 0 else { return nil }
        let ok = { d.possible($0 + zero) }
        delivery = PitchModel.average((0..<PitchModel.orders).map { Lesson.adapted(m.delivery[$0], cut, ok, order: $0) })
        let curve = view.plate.curve(plate, plateModel, from: 0)
        observe(all, past, now, ok)
        var seen = signals(d, from: 0, to: past, upTo: now)
        settle(seen, past)
        guard second >= 60 else { return }
        // The clearest pitches so far teach every model.
        let found = judge(seen, curve, slack: nil, use: use) { t, _ in d.possible(t + zero) }
        var picks: [Double] = []
        for i in PitchMath.best(found.map(\.score)) where found[i].score > 0.5 && found[i].t < past && picks.allSatisfy({ abs(found[i].t - $0) >= 8 }) {
            picks.append(found[i].t)
        }
        picks = Array(picks.prefix(12))
        guard picks.count >= 5 else { return }
        teach(d, picks, cut, past)
        peaks = []; next = 0
        observe(all, past, now, ok)
        seen = signals(d, from: 0, to: past, upTo: now)
        settle(seen, past)
    }

    // MARK: learning

    /// The model bent toward this clip: its clearest deliveries against the rest of the clip, half and half.
    private static func adapted(_ general: PitchModel, _ tr: PitcherTrack.Channels, _ possible: (Double) -> Bool, order: Int) -> PitchModel {
        var rnd = PythonRandom(5 + 1000 * order), model = general
        let end = tr.end
        for _ in 0..<3 {
            let c = curve(model, tr, 0..<end)
            let ps = highest(c, gap: 8).map { Double($0) / grid }.filter(possible)
            guard ps.count >= 10 else { return model }
            var rows: [PitchModel.Row] = []
            for t in ps.prefix(10) { rows += around(tr, t) }
            let avoid = ps.prefix(40), most = Double(end) / grid - 0.5
            var left = 600
            while left > 0 {
                let t = rnd.uniform(2.5, most)
                if avoid.allSatisfy({ abs(t - $0) > 0.3 }) { rows.append(.init(x: tr.moment(t), y: 0, weight: 1)); left -= 1 }
            }
            let own = PitchModel.fit(rows, l2: 1e-2, epochs: 20, seed: 1 + order)
            let thin = stride(from: 0, to: end, by: 3)
            let s1 = PitchMath.spread(thin.map { c[$0] }), s2 = PitchMath.spread(thin.map { own.score(tr.moment(Double($0) * (1 / grid))) })
            for i in model.w.indices { model.w[i] = (model.w[i] / s1 + own.w[i] / s2) / 2 }
            model.b = (model.b / s1 + own.b / s2) / 2
        }
        return model
    }

    /// The moment of a pitch, and the moments around it that aren't.
    private static func around(_ tr: PitcherTrack.Channels, _ t: Double) -> [PitchModel.Row] {
        [-0.05, 0, 0.05].map { .init(x: tr.moment(t + $0), y: 1, weight: 1) }
            + [-1.2, -0.7, -0.4, -0.25, 0.25, 0.4, 0.7, 1.2].map { .init(x: tr.moment(t + $0), y: 0, weight: 1) }
    }

    private mutating func teach(_ d: PitchDetector, _ picks: [Double], _ tr: PitcherTrack.Channels, _ past: Double) {
        let steps = stride(from: 50, to: Int(past * grid), by: 3).map { Double($0) / grid }
        let near = picks.flatMap { Lesson.around(tr, $0) }
        let own = PitchModel.average((0..<PitchModel.orders).map { o in
            var rnd = PythonRandom(6 + 1000 * o)
            let rest = (0..<600).map { _ in PitchModel.Row(x: tr.moment(steps[rnd.below(steps.count)]), y: 0, weight: 1) }
            return PitchModel.fit(near + rest, l2: 1e-2, epochs: 15, seed: 1 + o)
        })
        delivery = delivery.blended(with: own, over: stride(from: 0, to: steps.count, by: 2).map { tr.moment(steps[$0]) })
        func lesson(_ items: [(t: Double, x: [Double])], _ model: PitchModel) -> PitchModel {
            let items = items.filter { $0.t < past }
            var rows: [PitchModel.Row] = []
            func far(_ t: Double) -> Double { picks.map { abs(t - $0) }.min()! }
            for i in items where far(i.t) <= 0.15 { rows.append(.init(x: i.x, y: 1, weight: 2)) }
            guard rows.count >= 5 else { return model }
            for i in items where far(i.t) > 3 { rows.append(.init(x: i.x, y: 0, weight: 1)) }
            return model.blended(with: PitchModel.fit(rows, l2: 1e-1, epochs: 15), over: items.map(\.x))
        }
        ball = lesson(view.balls.paths.map { ($0.arrival(flight), $0.features) }, ball)
        pop = lesson(d.sounds.map { ($0.t - zero - delay, $0.x) }, pop)
    }

    // MARK: the delivery's curve

    private static func curve(_ m: PitchModel, _ tr: PitcherTrack.Channels, _ range: Range<Int>) -> [Double] {
        let last = tr.v[0].count - 1
        return range.map { i in
            var s = 0.0, w = 0
            for c in tr.v {
                for g in 0..<15 { s += m.w[w] * c[max(0, min(last, i - tr.first - 48 + 4 * g))]; w += 1 }
            }
            return s + m.b
        }
    }

    /// Local maxima, the higher one where two are within gap s, best first.
    private static func highest(_ c: [Double], gap: Double) -> [Int] {
        var kept: [Int] = []
        let p = c.indices.filter { i in c[max(0, i - 10)..<min(c.count, i + 11)].allSatisfy { $0 <= c[i] } }
        for i in p.sorted(by: { c[$0] != c[$1] ? c[$0] > c[$1] : $0 > $1 }) where kept.allSatisfy({ abs(Double(i) / grid - Double($0) / grid) >= gap }) { kept.append(i) }
        return kept
    }

    /// Finds the curve's peaks up to now, and what is ordinary and clear for the clip.
    private mutating func observe(_ all: PitcherTrack.Channels, _ past: Double, _ now: Double, _ possible: (Double) -> Bool) {
        let c = Lesson.curve(delivery, all, 0..<all.end)
        follow(c, from: 0, now)
        var old: [(v: Double, t: Double)] = []
        for p in peaks where Double(p.i) < past * grid { old.append((p.v, Double(p.i) / grid)) }
        old.sort { a, b in a.v != b.v ? a.v > b.v : a.t > b.t }
        var good: [Double] = old.filter { possible($0.t) }.map(\.v)
        if good.isEmpty { good = old.map(\.v) }
        clear = good.count >= 3
        guard clear else { return }
        let top = good.prefix(max(3, min(10, Int(past / 60))))
        low = PitchMath.median(old.map(\.v))
        let high: Double = top.reduce(0, +) / Double(top.count)
        let usual: Double = PitchMath.spread(Array(c.prefix(max(20, Int(past * grid)))))
        wide = max(high - low, 1.5 * usual)
    }

    /// Peaks that can't change any more, 1.6 s old. A higher one within 3 s hides a lower one only if it came first.
    private mutating func follow(_ c: [Double], from first: Int, _ now: Double) {
        while Double(next) / grid + 1.55 <= now, next - first + 10 < c.count {
            let i = next - first
            if c[max(0, i - 10)..<(i + 11)].allSatisfy({ $0 <= c[i] }), peaks.isEmpty || next - peaks.last!.i >= 60 || c[i] > peaks.last!.v {
                peaks.append((c[i], next))
            }
            next += 1
        }
    }

    // MARK: signals

    private func signals(_ d: PitchDetector, from a: Double, to b: Double, upTo now: Double) -> Signals {
        var s = Signals(delivery: [], ball: [], pop: [])
        if clear {
            for p in peaks where p.v > low {
                let t = Double(p.i) / grid
                if t >= a && t < b { s.delivery.append(PitchEvent(t: t, score: (p.v - low) / wide, done: t + 1.6)) }
            }
        }
        for p in view.balls.paths + (view.quiet?.paths ?? []) where p.t1 > a - 1 {
            let t = p.arrival(flight)
            if t >= a && t < b { s.ball.append(PitchEvent(t: t, score: ball.score(p.features), done: p.t1 + 0.2)) }
        }
        if hears { for e in d.sounds where e.t - zero >= a && e.t - zero < b { s.pop.append(PitchEvent(t: e.t - zero, score: pop.score(e.x), done: e.t - zero + 1.5)) } }
        return s
    }

    /// The sound's delay, how far ball and sound can be believed, and where the pitcher stands, from the clearest deliveries.
    private mutating func settle(_ s: Signals, _ past: Double) {
        let order = PitchMath.best(s.delivery.map(\.score)), top = order.prefix(15).map { s.delivery[$0].t }
        let gaps = top.compactMap { t -> Double? in
            var best: (Double, Double)?
            for p in s.pop {
                let late: Double = p.t - t
                if late >= -0.15, late <= 0.7, best == nil || (p.score, late) > best! { best = (p.score, late) }
            }
            return best?.1
        }
        let m = PitchMath.median(gaps)
        delay = gaps.count >= 6 && Double(gaps.filter { abs($0 - m) <= 0.12 }.count) >= Double(gaps.count) / 2 ? max(0, m) : 0
        func trust(_ e: [PitchEvent], _ least: Double, _ late: Double) -> Double {
            guard !top.isEmpty else { return 0.5 }
            let ts = e.filter { $0.score >= least }.map { $0.t - late }.sorted()
            func hit(_ t: Double) -> Bool { PitchMath.place(t + 0.25, in: ts, after: true) > PitchMath.place(t - 0.25, in: ts) }
            let end = max(ts.last ?? 0, top.max()!)
            var rest: [Double] = []
            for i in 0..<max(0, Int(end * 2)) {
                let t = Double(i) * 0.5
                if top.allSatisfy({ abs(t - $0) > 2 }) { rest.append(t) }
            }
            let there: Double = Double(top.filter(hit).count) / Double(top.count)
            let chance: Double = Double(rest.filter(hit).count) / Double(max(1, rest.count))
            return max(0, there - chance)
        }
        trustBall = trust(s.ball, 0, 0)
        trustPop = hears ? trust(s.pop, -2, delay) : 0
        rubber = view.pitcher.rubber(until: past, s.delivery)
    }

    // MARK: judging

    private struct Judged { var t: Double, score: Double, why: String }

    /// Moments where the signals meet, each scored by all that is near. slack: only what was complete that long after the
    /// first of them counts.
    private func judge(_ s: Signals, _ curve: PlateTrack.Curve, slack: Double?, use: String, _ possible: (Double, Double?) -> Bool) -> [Judged] {
        var ev: [(t: Double, k: Int, e: PitchEvent)] = []        // k: 0 delivery, 1 ball, 2 pop
        for (k, list) in [s.delivery, s.ball, s.pop].enumerated() where k < 2 || hears {
            for e in list where e.score >= [0.25, -2, -3][k] { ev.append((e.t - (k == 2 ? delay : 0), k, e)) }
        }
        let order = ev.indices.sorted { ev[$0].t != ev[$1].t ? ev[$0].t < ev[$1].t : $0 < $1 }
        ev = order.map { ev[$0] }
        guard let main = fused[use], let first = main["delivery"], let support = main["support"], let without = fused["ball+pop"]?["support"] else { return [] }
        var out: [Judged] = []
        for (t, k, e) in ev {
            var near = [(t: Double, e: PitchEvent)?](repeating: nil, count: 3)
            let a = PitchMath.place(t - 0.4, in: ev) { $0.t }, z = PitchMath.place(t + 0.4, in: ev, after: true) { $0.t }
            for f in ev[a..<z] where f.k != k {
                if let n = near[f.k], f.e.score <= n.e.score { continue }
                near[f.k] = (f.t, f.e)
            }
            near[k] = (t, e)
            var upTo: Double?
            if let slack {
                while let from = near.compactMap({ $0?.t }).min() {
                    upTo = from + slack
                    let late = (0..<3).filter { near[$0] != nil && near[$0]!.e.done > upTo! + 1e-9 }
                    guard let worst = late.max(by: { near[$0]!.e.done < near[$1]!.e.done }) else { break }
                    near[worst] = nil
                }
                if near[k] == nil { continue }
            }
            let ok = possible(t, upTo) ? 1.0 : 0.0, set = view.pitcher.onRubber(rubber, t)
            func score(_ k: Int) -> Double { near[k].map { max(-3, min(4, $0.e.score)) } ?? 0 }
            func parts(_ trust: [Double]) -> [Double] {
                var x: [Double] = []
                for (k, w) in zip([1, 2], trust) { x += [w, near[k] == nil ? 0 : w, w * score(k)] }
                return x + [1, max(-1, min(2, curve.at(t, upTo: upTo)))]
            }
            let own: [Double] = [near[0] == nil ? 0 : 1, score(0), ok, set > 0 ? 1 : 0, set < 0 ? 1 : 0]
            var total = first.score(own)
            total += support.score(parts(hears ? [trustBall, trustPop] : [trustBall]))
            if hears, let b = near[1], let p = near[2], b.e.score >= 0, p.e.score >= -2, min(trustBall, trustPop) >= 0.3, abs(b.t - p.t) <= 0.15 {
                total = max(total, without.score(parts([1, 1]) + [ok]))      // a clear ball and its sound, even if the delivery wasn't recognised
            }
            let time: Double
            if let b = near[1], b.e.score >= 0, trustBall >= 0.3 { time = b.t }
            else if let p = near[2], p.e.score >= -2, trustPop >= 0.3 { time = p.t }
            else { time = near.compactMap { $0?.t }.first! }
            var why: [String] = []
            for k in [1, 0, 2] { if let n = near[k] { why.append(["delivery", "ball", "pop"][k] + String(format: " %.1f at %.2f", n.e.score, n.t + zero)) } }
            out.append(Judged(t: time, score: total, why: why.joined(separator: ", ")))
        }
        return out
    }

    /// Everything worth weighing since some second.
    mutating func candidates(_ d: PitchDetector, now: Double, since: Double, last: Bool) -> [PitchDetector.Candidate] {
        let now = now - zero, since = since - zero, zero = zero
        guard since < end + 1 else { return [] }
        let from = max(0, min(next, Int((since - 4) * grid)) - 10)
        let first = max(0, next - 10), tr = view.pitcher.channels(track, from: max(0, first - 60))
        if tr.end > first { follow(Lesson.curve(delivery, tr, first..<tr.end), from: first, last ? .infinity : now) }
        let s = signals(d, from: max(start - 5, since - 3), to: min(end + 3, now + 1), upTo: now)
        let curve = view.plate.curve(plate, plateModel, from: from)
        func judged(_ slack: Double) -> [Double: Judged] {
            var got: [Double: Judged] = [:]
            for x in judge(s, curve, slack: slack, use: use, { d.possible($0 + zero, upTo: $1.map { $0 + zero }) }) where x.t >= start && x.t < end {
                let k = PitchMath.round(x.t, 3)
                if got[k] == nil || x.score > got[k]!.score { got[k] = x }
            }
            return got
        }
        let full = judged(PitchDetector.decide), early = judged(PitchDetector.decide - PitchDetector.look)
        return full.map { k, c in .init(t: c.t + zero, score: c.score, early: early[k]?.score ?? -9, why: c.why) }
    }
}

private extension PitchDetector {
    var modelsForLesson: PitchModels { models }
    var hears: Bool { hasSound && ears.loudest >= 1 }
}
