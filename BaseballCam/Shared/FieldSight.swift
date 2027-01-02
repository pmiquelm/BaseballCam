import CoreImage
import Foundation
import Vision

/// What the per-pitch director needs to know about the field, and nothing else: how much of the picture moves, who stands at the plate and on the
/// mound, and how fast people run. It takes the place of FrameAnalyzer, which reads everything ten times a second for the old director. This
/// one measures the motion as often, which costs next to nothing, but looks for people less often, and only in the wide picture.
///
/// What it says has FrameAnalyzer's form, so PitchGame, PlayJudge and GameContext can't tell the two apart. Between two looks for people it
/// repeats what the last one found.
final class FieldSight {
    struct Plan {
        /// Of ten readings a second, each so many-th looks for people.
        var every = 2
        /// Of those looks, each so many-th goes over the whole field; the others only look around the plate and the mound, once those are known.
        var whole = 2
        /// And each so many-th looks around the mound. The pitcher is small, so the whole field often misses them.
        var mound = 1
        /// The same around the plate.
        var plate = 1
        /// While the pitcher's place isn't sure, every reading looks at everything. The search counts how often each role was seen: with half
        /// the looks it settles later and changes its mind more often, and pitches are missed meanwhile.
        var searches = false
        /// The same while more moves in the picture than usual: this many times as much. That's when a play could be on, which PlayJudge tells
        /// from how fast people run, and the pitch itself is only called once most of that is over. 0: never.
        var moves = 0.0
        static var standard = Plan(searches: true)

        var name: String { "\(searches ? "s-" : "")\(moves > 0 ? "m\(moves)-" : "")\(every)-\(whole)-\(mound)-\(plate)" }
    }
    /// Readings a second.
    static let rate = 10.0

    struct Reading {
        /// Everybody seen in the last look, with their boxes.
        var features: FrameFeatures
        /// People were looked for in this very frame.
        var looked: Bool
    }

    private let plan: Plan, rules = DirectorConfig()
    private let grid = MotionGrid(), tracker = PersonTracker(), roles = RoleClassifier()
    private let request: VNDetectHumanRectanglesRequest = {
        let r = VNDetectHumanRectanglesRequest()
        r.upperBodyOnly = false
        SpeedEngine.tie(r, to: "neural engine")
        return r
    }()
    /// Looks for people half as often.
    var slower = false
    /// The pitcher's place isn't sure (PitchGame.searching).
    var searching = true
    /// Something moved a moment ago.
    private var moving = false
    private var closely: Bool { plan.searches && searching || moving }
    private var every: Int { (closely ? 1 : max(1, plan.every)) * (slower ? 2 : 1) }
    private var readings = 0, looks = 0, scan = 0
    private var last: FrameFeatures?
    /// How fast each person went when last seen, for those a look around the plate and mound doesn't cover.
    private var speeds: [Int: (t: Double, v: Double, height: Double)] = [:]

    init(plan: Plan = .standard) { self.plan = plan }

    /// An upright picture, about ten a second, in order.
    func read(_ buffer: CVPixelBuffer, time t: Double) -> Reading {
        let m = grid.update(with: buffer), cut = m.activeFraction > rules.globalChangeFraction
        // The camera was moved or bumped: who is where no longer holds.
        if cut { tracker.reset(); roles.reset(); speeds = [:]; last = nil; readings = 0; looks = 0 }
        moving = stirs(m.motion, cut, t)
        let look = readings % every == 0 || last == nil
        readings += 1
        var f = look ? people(buffer, t) : last!
        f.hostTime = t
        f.wideMotion = m.motion; f.wideActiveFraction = m.activeFraction
        f.brightnessShift = m.brightnessShift; f.globalChange = cut
        last = f
        return Reading(features: f, looked: look)
    }

    /// The motion of the last minute, and until when people are looked at closely because of it.
    private var motions: [(t: Double, v: Double)] = [], stirred = -Double.infinity
    private static let window = 60.0, lasts = 1.0

    /// More than usual moves, or did until a second ago. Usual is the middle of the last minute.
    private func stirs(_ v: Double, _ cut: Bool, _ t: Double) -> Bool {
        guard plan.moves > 0 else { return false }
        if cut { motions = []; stirred = -.infinity; return false }
        if let last = motions.last, t < last.t { motions = []; stirred = -.infinity }
        if motions.count >= 50, v > plan.moves * max(motions.map(\.v).sorted()[motions.count / 2], rules.baselineFloor) { stirred = t }
        motions.append((t, v))
        if let first = motions.first, t - first.t > Self.window { motions.removeFirst() }
        return t - stirred < Self.lasts
    }

    private struct Seen { var box: CGRect, confidence: Double }        // top-left, normalised

    private func people(_ buffer: CVPixelBuffer, _ t: Double) -> FrameFeatures {
        let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)), aspect = Double(size.width / max(size.height, 1))
        let image = CIImage(cvPixelBuffer: buffer), top = rules.ignoreTopFraction
        func due(_ n: Int) -> Bool { closely || n > 0 && looks % n == 0 }
        let plate = plateCrop(aspect), whole = plate == nil || due(plan.whole)
        var found: [FrameAnalyzer.Detection] = []
        func add(_ r: CGRect, _ keep: (CGRect) -> Bool = { _ in true }) {
            for s in see(image, r, size) where keep(s.box) {
                // suppressOverlaps and the tracker count from the bottom, as Vision does.
                found.append(.init(box: CGRect(x: s.box.minX, y: 1 - s.box.maxY, width: s.box.width, height: s.box.height), confidence: s.confidence, source: "rect"))
            }
        }
        if whole {       // two halves: on the whole picture Vision finds few. Who is cut by one's edge is whole in the other.
            add(CGRect(x: 0, y: top, width: 0.55, height: 1 - top)) { $0.maxX < 0.545 }
            add(CGRect(x: 0.45, y: top, width: 0.55, height: 1 - top)) { $0.minX > 0.455 }
        }
        if let plate, due(plan.plate) { add(plate) }
        if due(plan.mound), let mound = moundCrop(aspect) { add(mound) }
        looks += 1

        let boxes = FrameAnalyzer.suppressOverlaps(found.filter { $0.confidence >= rules.personMinConfidence && Double($0.box.midY) < 1 - top }).map(\.box)
        let tracked = tracker.update(boxes: boxes, time: t, aspect: aspect)
        for (b, p) in zip(boxes, tracked) { if let v = p.speed { speeds[p.id] = (t, v, Double(b.height)) } }
        // Runners in the outfield are only looked for with the whole field: until the next time they're taken to go on.
        let hold = (Double(every * (closely ? 1 : max(1, plan.whole))) - 0.5) / Self.rate
        speeds = speeds.filter { t - $0.value.t < hold && t >= $0.value.t }
        // Someone far taller than the people at the plate is right in front of the camera.
        let near = roles.plateSamples >= RoleClassifier.samplesNeeded && roles.plateHeight > 0 ? rules.nearCameraFactor * roles.plateHeight : .infinity
        let fast = speeds.values.filter { $0.height < near }.map(\.v)

        func turned(_ b: CGRect) -> CGRect { CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height) }
        var all = zip(boxes, tracked).map { PersonObservation(id: $1.id, box: FrameAnalyzer.uncut(turned($0), aspect: aspect), speed: $1.speed, pose: nil) }
        // Missed for a moment, or hidden like the catcher behind the umpire: still there.
        all += tracker.coasting.map { PersonObservation(id: $0.id, box: turned($0.box), speed: speeds[$0.id]?.v ?? 0, pose: nil) }
        let who = roles.classify(all, time: t, aspect: aspect, runnerSpeed: rules.runnerSpeed)
        return FrameFeatures(hostTime: t, wideMotion: 0, wideActiveFraction: 0, teleMotion: 0, people: boxes.count,
                             movers: fast.filter { $0 >= rules.runnerSpeed }.count, maxPersonSpeed: fast.max() ?? 0,
                             personBoxes: zip(all, who).map { p, r in
                                 func r4(_ v: CGFloat) -> Double { (Double(v) * 10_000).rounded() / 10_000 }
                                 return PersonBox(id: p.id, x: r4(p.box.minX), y: r4(p.box.minY), w: r4(p.box.width), h: r4(p.box.height),
                                                  speed: p.speed.map { ($0 * 100).rounded() / 100 }, role: r.rawValue)
                             },
                             scene: roles.scene(all, roles: who))
    }

    private func see(_ image: CIImage, _ region: CGRect, _ size: CGSize) -> [Seen] {
        guard let (handler, r) = PitchPose.handler(image, region, size), (try? handler.perform([request])) != nil else { return [] }
        return (request.results ?? []).map { o in
            let b = o.boundingBox
            return Seen(box: CGRect(x: r.minX + b.minX * r.width, y: r.minY + (1 - b.maxY) * r.height, width: b.width * r.width, height: b.height * r.height),
                        confidence: Double(o.confidence))
        }
    }

    // MARK: where to look closer. The sizes are FrameAnalyzer's.

    /// 4:3, around a point.
    private static func crop(_ x: Double, _ y: Double, height: Double, _ aspect: Double) -> CGRect {
        let h = min(max(height, 0.12), 1), w = min(h * 4 / 3 / aspect, 1)
        return CGRect(x: min(max(x - w / 2, 0), 1 - w), y: min(max(y - h / 2, 0), 1 - h), width: w, height: h)
    }

    private func plateCrop(_ aspect: Double) -> CGRect? {
        guard let p = roles.plate, roles.plateSamples >= 10, roles.plateHeight > 0 else { return nil }
        return Self.crop(Double(p.x), Double(p.y) - 0.3 * roles.plateHeight, height: 2.6 * roles.plateHeight, aspect)
    }

    /// Until the mound is known, the line above the plate is gone over, one part a look.
    private func moundCrop(_ aspect: Double) -> CGRect? {
        guard let p = roles.plate, roles.plateSamples >= 10, roles.plateHeight > 0 else { return nil }
        if let m = roles.mound, roles.moundSamples >= 10, roles.moundHeight > 0 {
            return Self.crop(Double(m.x), Double(m.y) - 0.5 * roles.moundHeight, height: 6 * roles.moundHeight, aspect)
        }
        var parts: [(y: Double, height: Double)] = []
        for scale in [1.8, 0.9, 0.45] {
            let h = scale * roles.plateHeight
            var y = Double(p.y) - 0.5 * roles.plateHeight - h / 2
            while y > rules.ignoreTopFraction && parts.count < 24 { parts.append((y, h)); y -= h / 2 }
        }
        guard !parts.isEmpty else { return nil }
        scan = (scan + 1) % parts.count
        return Self.crop(Double(p.x), parts[scan].y, height: parts[scan].height, aspect)
    }
}
