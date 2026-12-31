import CoreImage
import Foundation
import Vision

// The live pitch detector on real pictures: reads what the version needs from each frame, with the same code as the lab's
// scan, and hands it to PitchDetector. The speed test decides when each reading runs and times it (SpeedTest.swift).

/// The parts of the picture that are read for pitches.
struct PitchRegion {
    var mound: CGRect, plate: CGRect, corridor: CGRect
    /// The pitcher: middle, feet and height, as fractions of the frame.
    var x: Double, feet: Double, height: Double

    /// As Tools/Bench/mound.py's regions(): around a pitcher standing there and everybody at the plate.
    init(x: Double, feet: Double, height h: Double, plates: [CGRect]) {
        self.x = x; self.feet = feet; height = PitchMath.round(h, 4)
        func inside(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> CGRect {
            let l = max(0, a), t = max(0, b), r = min(1, c), u = min(1, d)
            return CGRect(x: PitchMath.round(l, 4), y: PitchMath.round(t, 4), width: PitchMath.round(r - l, 4), height: PitchMath.round(u - t, 4))
        }
        let u = plates.dropFirst().reduce(plates[0]) { $0.union($1) }
        let left = Double(u.minX), top = Double(u.minY), right = Double(u.maxX), bottom = Double(u.maxY)
        let w = right - left, tall = bottom - top, head = feet - h
        mound = inside(x - 0.9 * h, head - 0.35 * h, x + 0.9 * h, head + 1.25 * h)
        plate = inside(left - 0.2 * w, top - 0.15 * tall, right + 0.2 * w, bottom + 0.15 * tall)
        corridor = inside(min(x - 0.22 * h, left) - 0.5 * h, head - 0.3 * h, max(x + 0.22 * h, right) + 0.5 * h, top + 0.75 * tall)
    }

    /// Near enough that starting again isn't worth it.
    func isLike(_ o: PitchRegion) -> Bool {
        guard abs(o.x - x) < 0.3 * height, abs(o.feet - feet) < 0.2 * height, o.height / height > 0.8, o.height / height < 1.25 else { return false }
        let both = plate.intersection(o.plate), shared = both.isNull ? 0 : Double(both.width * both.height)
        let all: Double = Double(plate.width * plate.height) + Double(o.plate.width * o.plate.height)
        return shared > 0.6 * (all - shared)
    }
}

/// Says where the pitcher stands: time in, region out. This one asks the app's own analysis, as the lab does in a clip's first
/// 20 seconds. The lab then searches the picture for him, which this doesn't do yet.
struct PitcherFinder {
    static let name = "without the pitcher search"
    /// Told where he is instead of looking (for tests of the lab tool).
    var told: PitchRegion?
    private var boxes: [String: [CGRect]] = [:], seen = 0

    /// When to look again.
    static func next(after t: Double) -> Double { t < 10 ? 10 : t < 20 ? 20 : (t / 30).rounded(.down) * 30 + 30 }

    mutating func add(_ people: [PersonBox], shift: (x: Double, y: Double)) {
        defer { seen += 1 }
        guard seen % 3 == 0 else { return }
        for p in people {
            guard let r = p.role, "PCBU".contains(r) else { continue }
            boxes[r, default: []].append(CGRect(x: p.x - shift.x, y: p.y - shift.y, width: p.w, height: p.h))
        }
    }

    func region() -> PitchRegion? {
        if let told { return told }
        func usual(_ r: String) -> CGRect? {
            guard let b = boxes[r], b.count >= 10 else { return nil }
            func m(_ k: (CGRect) -> CGFloat) -> Double { PitchMath.median(b.map { Double(k($0)) }) }
            return CGRect(x: m { $0.origin.x }, y: m { $0.origin.y }, width: m { $0.size.width }, height: m { $0.size.height })
        }
        guard let p = usual("P") else { return nil }
        let x = Double(p.midX), feet = Double(p.maxY), h = Double(p.height)
        var plates = ["C", "B", "U"].compactMap(usual)
        if plates.isEmpty { plates = [CGRect(x: x - 1.5 * h, y: feet - 0.2 * h, width: 3 * h, height: 2 * h)] }
        return PitchRegion(x: x, feet: feet, height: h, plates: plates)
    }
}

/// Reads one region's pictures. Crops must come from one queue, bodies from one queue.
final class PitchSight {
    let id: Int, from: Double, region: PitchRegion, size: CGSize, version: PitchVersion, fps: Double
    private let ctx = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
    private let mound: Gray, plate: Gray, corridor: Gray
    private let ballMin: Int, ballMax: Int
    private var turned = (x: 0.0, y: 0.0)
    private let request = VNDetectHumanBodyPoseRequest()

    /// from: the game's second it is used from.
    init(id: Int, from: Double, region: PitchRegion, size: CGSize, version: PitchVersion, fps: Double) {
        self.id = id; self.from = from; self.region = region; self.size = size; self.version = version; self.fps = fps
        mound = Gray(region: region.mound, frame: size, maxWidth: 96)
        plate = Gray(region: region.plate, frame: size, maxWidth: 96)
        corridor = Gray(region: region.corridor, frame: size, maxWidth: 720)
        // The ball's size against the pitcher's, as in PitchScan.
        let px = region.height * Double(size.height) * Double(corridor.scale)
        ballMax = max(16, Int(pow(px * 0.12, 2)))
        ballMin = max(2, Int(0.5 * .pi / 4 * pow(px / 25, 2)))
    }

    private static func r3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }

    /// Every frame: the motion and the ball candidates.
    func crops(_ image: CIImage, _ t: Double, shift: (x: Double, y: Double), _ clock: SpeedClock) -> PitchFrame {
        var f = PitchFrame()
        f.t = t - from
        f.shift = (Self.r3(shift.x), Self.r3(shift.y))
        if shift != turned {
            turned = shift
            for g in [mound, plate, corridor] { g.shift(shift.x, shift.y, frame: size) }
        }
        clock.time(.crops) { mound.read(image, ctx); plate.read(image, ctx); corridor.read(image, ctx) }
        clock.time(.motion) {
            if let m = mound.motion() { f.mound = (Self.r3(m[0]), Self.r3(m[3]), Self.r3(m[4])) }
            if let p = plate.motion() { f.plate = (Self.r3(p[0]), Self.r3(p[3]), Self.r3(p[4])) }
        }
        clock.time(.ball) {
            let (blobs, global) = corridor.blobs(minArea: ballMin, maxArea: ballMax)
            f.balls = blobs.map { $0.map(Self.r3) }
            f.global = global
        }
        if version.quietBall {
            clock.time(.ballNoise) { f.quietBalls = corridor.quietBlobs(fps: fps, minArea: ballMin, maxArea: ballMax).map { $0.map(Self.r3) } }
        }
        return f
    }

    /// The bodies wanted in this frame.
    func bodies(_ image: CIImage, _ t: Double, pitcher: Bool, plate: Bool, shift: (x: Double, y: Double), _ clock: SpeedClock) -> PitchFrame {
        var f = PitchFrame()
        f.t = t - from
        f.shift = (Self.r3(shift.x), Self.r3(shift.y))
        func moved(_ r: CGRect) -> CGRect {
            CGRect(x: min(max(0, r.minX + shift.x), 1 - r.width), y: min(max(0, r.minY + shift.y), 1 - r.height), width: r.width, height: r.height)
        }
        if pitcher {
            clock.time(.pitcher) {
                let r = moved(region.mound), all = PitchPose.bodies(image, region: r, frame: size, request: request)
                // The one nearest the middle, as in PitchScan.
                func far(_ j: [Double]) -> Double {
                    var x = 0.0, y = 0.0, n = 0.0
                    for i in 0..<15 where j[3 * i] >= 0 { x += j[3 * i]; y += j[3 * i + 1]; n += 1 }
                    return n == 0 ? 9 : hypot(x / n - Double(r.midX), y / n - Double(r.midY))
                }
                f.pitcher = all.min { far($0) < far($1) }.map { $0.map(Self.r3) }
            }
        }
        if plate {
            clock.time(.plate) {
                f.bodies = PitchPose.bodies(image, region: moved(region.plate), frame: size, request: request)
                    .filter { b in (0..<15).filter { b[3 * $0 + 2] > 0.2 }.count >= 6 }.map { $0.map(Self.r3) }
            }
        }
        return f
    }
}

/// How far the camera has turned since the first picture, from a look every 2 s.
struct CameraWatch {
    private var first: Outline?
    private var seen: [(x: Double, y: Double)] = []
    private(set) var shift = (x: 0.0, y: 0.0)

    mutating func look(_ image: CIImage, _ ctx: CIContext) {
        let e = image.extent
        guard e.width > 0, let small = ctx.createCGImage(image.transformed(by: CGAffineTransform(scaleX: 640 / e.width, y: 360 / e.height)),
                                                         from: CGRect(x: 0, y: 0, width: 640, height: 360)), let now = Outline(small) else { return }
        guard let first else { self.first = now; seen = [(0, 0)]; return }
        guard let m = first.moved(to: now) else { return }
        seen = seen.suffix(2) + [(m.0, m.1)]
        guard seen.count == 3 else { return }
        // The median of three, so that one bad match doesn't count.
        let x = PitchMath.median(seen.map(\.x)), y = PitchMath.median(seen.map(\.y))
        guard abs(x) < 0.3, abs(y) < 0.3, hypot((x - shift.x) * 16 / 9, y - shift.y) > 0.01 else { return }
        shift = (PitchMath.round(x, 4), PitchMath.round(y, 4))
    }
}

/// One game (or clip) being watched. Readings may be handed over from any queue; `advance` belongs to one.
final class PitchGame {
    let version: PitchVersion, size: CGSize
    private let models: PitchModels, clock: SpeedClock
    private let lock = NSLock()

    // Handed over and not used yet. Under the lock.
    private var current: PitchSight?
    private var turned = (x: 0.0, y: 0.0)
    private var newest = 0.0, fps = 30.0
    private var frames: [(sight: Int, f: PitchFrame)] = [], bodies: [(sight: Int, f: PitchFrame)] = []
    private var analysed: [(f: FrameFeatures, t: Double, shift: (x: Double, y: Double))] = []
    private var samples: [Int16] = [], loudness: [Float] = [], soundFrom = 0       // from this 10 ms on

    // Only touched by the sound's queue and by the camera watch's.
    private var microphone: PitchMicrophone?, heard = 0
    private var watch = CameraWatch()
    private let watchCtx = CIContext(options: [.cacheIntermediates: false])

    // Only touched by `advance`.
    private var finder = PitcherFinder(), choice = 10.0
    private var detector: PitchDetector?, view: PitchView?, learned = 0
    private(set) var regions: [(t: Double, region: PitchRegion)] = []

    init(version: PitchVersion, models: PitchModels, size: CGSize, clock: SpeedClock, told: PitchRegion? = nil) {
        self.version = version; self.models = models; self.size = size; self.clock = clock
        finder.told = told
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    /// What to read a frame with; nil until the pitcher has been found.
    var sight: (sight: PitchSight, shift: (x: Double, y: Double))? { locked { current.map { ($0, turned) } } }

    /// A new frame has come, whatever will be read in it.
    func arrived(_ t: Double, fps f: Double) { locked { newest = max(newest, t); fps = f } }

    func add(frame f: PitchFrame, from s: PitchSight) { locked { frames.append((s.id, f)) } }
    func add(bodies f: PitchFrame, from s: PitchSight) { locked { bodies.append((s.id, f)) } }

    /// A frame nobody had time to look at: the ball's path has a hole there.
    func missed(_ t: Double, from s: PitchSight) {
        var f = PitchFrame()
        f.t = t - s.from
        locked { frames.append((s.id, f)) }
    }

    func add(analysis f: FrameFeatures, at t: Double) { locked { analysed.append((f, t, turned)) } }

    /// Every 2 s.
    func look(_ image: CIImage) {
        clock.time(.camera) { watch.look(image, watchCtx) }
        let s = watch.shift
        locked { turned = s }
    }

    /// Mono sound that begins at second t.
    func add(sound: [Float], rate: Double, at t: Double) {
        var part = sound, t = t
        if microphone == nil {                                  // begins at whole 10 ms
            let first = max(0, (t * 100).rounded(.up)), skip = max(0, Int(((first / 100 - t) * rate).rounded()))
            guard skip < part.count else { return }
            part.removeFirst(skip)
            t = first / 100
            microphone = PitchMicrophone(rate: rate)
            heard = Int((t * rate).rounded())
            locked { soundFrom = Int(first) }
        }
        guard microphone?.rate == rate else { return }
        let late = Int((t * rate).rounded()) - heard            // a hole is filled with silence, an overlap left out
        if abs(late) > Int(rate / 50) {
            if late > 0 { part = [Float](repeating: 0, count: min(late, Int(rate) * 60)) + part } else { part.removeFirst(min(part.count, -late)) }
        }
        heard += part.count
        let from = SpeedMachine.now
        let out = microphone!.feed(part)
        if !part.isEmpty { clock.add(.sound, (SpeedMachine.now - from) * rate / Double(part.count)) }       // for a second of sound
        locked { samples += out.samples; loudness += out.loudness }
    }

    /// Everything up to second `now` has been handed over (what comes later than that is used the next time).
    func advance(_ now: Double, last: Bool = false) -> [PitchCall] {
        let from = SpeedMachine.now
        lock.lock()
        let who = analysed.prefix { $0.t <= now }
        analysed.removeFirst(who.count)
        lock.unlock()
        for a in who { if let p = a.f.personBoxes { finder.add(p, shift: a.shift) } }
        if now >= choice {
            choice = PitcherFinder.next(after: now)
            if let r = finder.region(), regions.last.map({ !$0.region.isLike(r) }) ?? true { begin(r) }
        }
        guard let detector, let view, let sight = locked({ current }) else {
            // Nothing will ask for this sound any more.
            locked { let n = max(0, loudness.count - 200); loudness.removeFirst(n); samples.removeFirst(n * 160); soundFrom += n }
            return []
        }
        let t = now - sight.from
        lock.lock()
        var f = frames.filter { $0.sight == sight.id && $0.f.t <= t }.map(\.f), b = bodies.filter { $0.sight == sight.id && $0.f.t <= t }.map(\.f)
        frames.removeAll { $0.sight != sight.id || $0.f.t <= t }
        bodies.removeAll { $0.sight != sight.id || $0.f.t <= t }
        let n = max(0, min(loudness.count, Int(now * 100) - soundFrom))
        let loud = Array(loudness.prefix(n)), pcm = Array(samples.prefix(n * 160))
        loudness.removeFirst(n); samples.removeFirst(n * 160); soundFrom += n
        lock.unlock()
        f.sort { $0.t < $1.t }
        b.sort { $0.t < $1.t }
        for x in f { view.add(x) }
        for x in b { view.add(bodies: x) }
        for a in who where a.t >= sight.from {
            detector.add(a.t - sight.from, umpire: a.f.scene?.umpire ?? false, batter: a.f.scene?.batterAtPlate ?? false, catcher: a.f.scene?.catcher ?? false)
        }
        if n > 0 { detector.add(samples: pcm, loudness: loud) }
        let calls = detector.step(t, last: last)
        var lessons = 0.0
        for l in detector.lessonTimes.dropFirst(learned) where l.t > 0 { clock.add(.learning, l.took); lessons += l.took }
        learned = detector.lessonTimes.count
        clock.add(.deciding, SpeedMachine.now - from - lessons)
        return calls.map { c in
            PitchCall(t: PitchMath.round(c.t + sight.from, 2), said: PitchMath.round(c.said + sight.from, 2), score: c.score, why: c.why)
        }
    }

    /// Starts reading another part of the picture. What was learned about the last one says nothing about it.
    private func begin(_ r: PitchRegion) {
        let d = PitchDetector(version: version, models: models)
        lock.lock()
        // Whole 10 ms, so that picture and sound have the same zero.
        let from = (newest * 100).rounded(.up) / 100
        let s = PitchSight(id: (current?.id ?? 0) + 1, from: from, region: r, size: size, version: version, fps: fps)
        current = s
        let gone = min(loudness.count, max(0, Int((from * 100).rounded()) - soundFrom))
        loudness.removeFirst(gone); samples.removeFirst(gone * 160); soundFrom += gone
        lock.unlock()
        let v = PitchView(version: version, mound: r.mound, height: r.height, size: size, fps: s.fps)
        d.use(v, from: 0)
        detector = d
        view = v
        learned = 0
        regions.append((from, r))
    }
}
