import Accelerate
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
        mound = Self.mound(x: x, feet: feet, height: h)
        plate = inside(left - 0.2 * w, top - 0.15 * tall, right + 0.2 * w, bottom + 0.15 * tall)
        corridor = inside(min(x - 0.22 * h, left) - 0.5 * h, head - 0.3 * h, max(x + 0.22 * h, right) + 0.5 * h, top + 0.75 * tall)
    }

    init(x: Double, feet: Double, height: Double, mound: CGRect, plate: CGRect, corridor: CGRect) {
        self.x = x; self.feet = feet; self.height = height; self.mound = mound; self.plate = plate; self.corridor = corridor
    }

    static func mound(x: Double, feet: Double, height h: Double) -> CGRect {
        let l = max(0, x - 0.9 * h), t = max(0, feet - 1.35 * h), r = min(1, x + 0.9 * h), u = min(1, feet + 0.25 * h)
        return CGRect(x: PitchMath.round(l, 4), y: PitchMath.round(t, 4), width: PitchMath.round(r - l, 4), height: PitchMath.round(u - t, 4))
    }

    /// Names it in saved readings.
    var name: String { [mound, plate, corridor].flatMap { [$0.minX, $0.minY, $0.width, $0.height] }.map { String(Int(($0 * 10000).rounded())) }.joined(separator: "_") }
    var place: PitchPlace { PitchPlace(x: x, feet: feet, height: height) }

    /// Near enough that starting again isn't worth it.
    func isLike(_ o: PitchRegion) -> Bool {
        guard abs(o.x - x) < 0.3 * height, abs(o.feet - feet) < 0.2 * height, o.height / height > 0.8, o.height / height < 1.25 else { return false }
        let both = plate.intersection(o.plate), shared = both.isNull ? 0 : Double(both.width * both.height)
        let all: Double = Double(plate.width * plate.height) + Double(o.plate.width * o.plate.height)
        return shared > 0.6 * (all - shared)
    }
}

/// Reads one place where the pitcher may be standing, for PitcherSearch: the motion in every frame, the body now and then.
final class PlaceSight {
    let index: Int, place: PitchPlace, from: Double, round: Int
    private let size: CGSize, home: CGRect, grey: Gray, request = PitchPose.request()
    private let ctx = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
    private var turned = (x: 0.0, y: 0.0)

    let region: PitchRegion, fps: Double
    private(set) lazy var watch = WatchSight(region: region, size: size)
    var watched = 0
    fileprivate var seer: PitchWatch?, told = 0             // of `advance`

    init(index: Int, place p: PitchPlace, from: Double, round: Int, size: CGSize, region: PitchRegion, fps: Double) {
        self.region = region; self.fps = fps
        self.round = round; self.index = index; self.from = from; place = p; self.size = size
        home = PitchRegion.mound(x: p.x, feet: p.feet, height: p.height)
        grey = Gray(region: home, frame: size, maxWidth: 96)
    }

    func read(_ image: CIImage, _ t: Double, body: Bool, shift: (x: Double, y: Double), _ clock: SpeedClock) -> PitchFrame {
        var f = PitchFrame()
        f.t = t
        f.shift = (PitchSight.r3(shift.x), PitchSight.r3(shift.y))
        if shift != turned { turned = shift; grey.shift(shift.x, shift.y, frame: size) }
        clock.time(.search) {
            grey.read(image, ctx)
            if let m = grey.motion() { f.mound = (PitchSight.r3(m[0]), PitchSight.r3(m[3]), PitchSight.r3(m[4])) }
            if body { f.pitcher = PitchPose.nearest(image, region: grey.region, frame: size, request: request).map { $0.map(PitchSight.r3) } }
        }
        return f
    }
}

/// Everybody in the picture, looked for in enlarged overlapping tiles so that small players far away are seen too, as the app's own
/// analysis often doesn't. Only while the pitcher's place isn't sure.
final class PeopleSight {
    /// Off only to compare.
    static var on = true
    /// It takes a second or more, so it's done 5 s before the search looks again and nothing has to wait for it.
    static func after(_ t: Double) -> Double { t < 5 ? 5 : t < 15 ? 15 : ((t + 5) / 30).rounded(.down) * 30 + 25 }
    private let request: VNDetectHumanRectanglesRequest = {
        let r = VNDetectHumanRectanglesRequest()
        r.upperBodyOnly = false
        SpeedEngine.tie(r, to: "neural engine")     // left to itself, it ran up to 6 times slower on another part in 5 of 8 starts
        return r
    }()
    private static let tiles: [CGRect] = {
        var out: [CGRect] = []
        for w in [0.5, 0.25, 0.16] {
            for x in stride(from: 0.0, through: 1 - w / 2, by: w / 2) {
                for y in stride(from: w == 0.5 ? 0.25 : 0.2, through: 1 - w / 2, by: w / 2) {
                    let tile = CGRect(x: min(x, 1 - w), y: min(y, 1 - w), width: w, height: w)
                    if !out.contains(where: { $0.width == tile.width && abs($0.minX - tile.minX) < 0.001 && abs($0.minY - tile.minY) < 0.001 }) { out.append(tile) }
                }
            }
        }
        return out
    }()

    func read(_ image: CIImage, frame: CGSize) -> [CGRect] {
        var found: [(CGRect, Float)] = []
        for tile in Self.tiles {
            guard let (handler, r) = PitchPose.handler(image, tile, frame), (try? handler.perform([request])) != nil else { continue }
            for o in request.results ?? [] where o.confidence >= 0.3 {
                let b = o.boundingBox
                // Somebody cut by the tile's edge is whole in the next one.
                if (b.minX < 0.01 && r.minX > 0) || (b.maxX > 0.99 && r.maxX < 0.999) || (b.minY < 0.01 && r.maxY < 0.999) || (b.maxY > 0.99 && r.minY > 0) { continue }
                found.append((CGRect(x: r.minX + b.minX * r.width, y: r.minY + (1 - b.maxY) * r.height, width: b.width * r.width, height: b.height * r.height), o.confidence))
            }
        }
        var kept: [CGRect] = []
        for f in found.sorted(by: { $0.1 > $1.1 }) where !kept.contains(where: { k in
            let i = k.intersection(f.0)
            return !i.isNull && i.width * i.height > 0.45 * min(k.width * k.height, f.0.width * f.0.height)
        }) { kept.append(f.0) }
        return kept
    }
}

/// The mound and the plate as the small grey pictures PitchNet learned from (the lab's Crops.swift).
final class WatchSight {
    private let boxes: [(box: CGRect, w: Int, h: Int)], size: CGSize
    private let ctx = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull(), .outputColorSpace: NSNull()])

    init(region r: PitchRegion, size: CGSize) {
        self.size = size
        let W = Double(size.width), H = Double(size.height), tall = r.height * H
        let side = max(Double(r.plate.width) * W, Double(r.plate.height) * H)
        boxes = [(CGRect(x: r.x * W - 1.1 * tall, y: r.feet * H - 1.45 * tall, width: 2.2 * tall, height: 1.76 * tall), 80, 64),
                 (CGRect(x: Double(r.plate.midX) * W - side / 2, y: Double(r.plate.midY) * H - side / 2, width: side, height: side), 72, 72)]
    }

    /// Core Image waits for the graphics chip; off only to compare.
    static var direct = true
    private struct Taps { var at: [Int], w: [Float], n: Int }            // for each pixel: its first one in the frame, and n weights
    private var taps: [(x: Double, y: Double, across: Taps, down: Taps)?] = [nil, nil]

    /// Lanczos over 3 pixels of the smaller picture, as Core Image's own scaling.
    private static func lanczos(from a: Double, scale s: Double, _ count: Int) -> Taps {
        let r = max(1, 1 / s), reach = 3 * r, n = Int((2 * reach).rounded(.up)) + 1
        var t = Taps(at: [], w: [], n: n)
        for i in 0..<count {
            let mid = a + (Double(i) + 0.5) / s - 0.5, first = Int((mid - reach).rounded(.up))
            var w = (0..<n).map { k -> Double in
                let u = Double.pi * (Double(first + k) - mid) / r
                return abs(u) >= 3 * Double.pi ? 0 : abs(u) < 1e-9 ? 1 : 3 * sin(u) * sin(u / 3) / (u * u)
            }
            let sum = w.reduce(0, +)
            for k in 0..<n { w[k] /= sum }
            t.at.append(first)
            t.w += w.map(Float.init)
        }
        return t
    }

    /// The same picture taken straight from the frame's grey plane.
    private func plain(_ i: Int, _ b: CVPixelBuffer, _ x: Double, _ y: Double, _ s: Double) -> [UInt8] {
        let w = boxes[i].w, h = boxes[i].h
        if taps[i].map({ $0.x != x || $0.y != y }) ?? true { taps[i] = (x, y, Self.lanczos(from: x, scale: s, w), Self.lanczos(from: y, scale: s, h)) }
        let (_, _, across, down) = taps[i]!
        CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let p = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        let W = CVPixelBufferGetWidthOfPlane(b, 0), H = CVPixelBufferGetHeightOfPlane(b, 0)
        let left = across.at[0], n = across.at[w - 1] + across.n - left, top = down.at[0], rows = down.at[h - 1] + down.n - top
        // The part of the frame it needs, the border going on outside it.
        var part = [Float](repeating: 0, count: n * rows)
        let a = min(max(0, left), W - 1), z = max(a + 1, min(W, left + n)), lead = min(n - 1, max(0, a - left)), count = min(z - a, n - lead)
        part.withUnsafeMutableBufferPointer { o in
            for r in 0..<rows {
                let from = p + min(H - 1, max(0, top + r)) * row, to = o.baseAddress! + r * n
                vDSP_vfltu8(from + a, 1, to + lead, 1, vDSP_Length(count))
                for k in 0..<lead { to[k] = to[lead] }
                for k in (lead + count)..<max(lead + count, n) { to[k] = to[lead + count - 1] }
            }
        }
        var line = [Float](repeating: 0, count: n), out = [UInt8](repeating: 0, count: w * h)
        for yy in 0..<h {
            part.withUnsafeBufferPointer { q in down.w.withUnsafeBufferPointer { d in
                vDSP_mmul(d.baseAddress! + yy * down.n, 1, q.baseAddress! + (down.at[yy] - top) * n, 1, &line, 1, 1, vDSP_Length(n), vDSP_Length(down.n))
            } }
            line.withUnsafeBufferPointer { l in across.w.withUnsafeBufferPointer { c in
                for xx in 0..<w {
                    var v: Float = 0
                    vDSP_dotpr(l.baseAddress! + across.at[xx] - left, 1, c.baseAddress! + xx * across.n, 1, &v, vDSP_Length(across.n))
                    out[yy * w + xx] = UInt8(max(0, min(255, v + 0.5)))
                }
            } }
        }
        return out
    }

    func read(_ image: CIImage, shift: (x: Double, y: Double)) -> [[UInt8]] {
        if Self.direct, let b = image.pixelBuffer, CVPixelBufferIsPlanar(b) {
            return boxes.indices.map { i in
                let q = boxes[i].box
                return plain(i, b, Double(q.minX) + shift.x * Double(size.width), Double(q.minY) + shift.y * Double(size.height), Double(boxes[i].w) / Double(q.width))
            }
        }
        return boxes.map { b, w, h in
            let s = Double(w) / Double(b.width), W = Double(size.width), H = Double(size.height)
            let x = Double(b.minX) + shift.x * W, y = H - (Double(b.minY) + shift.y * H) - Double(b.height)
            let img = image.clampedToExtent()
                .cropped(to: CGRect(x: x - 8 / s, y: y - 8 / s, width: Double(b.width) + 16 / s, height: Double(b.height) + 16 / s))
                .applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": s, "inputAspectRatio": 1.0])
                .transformed(by: CGAffineTransform(translationX: -x * s, y: -y * s))
            let row = (w + 15) / 16 * 16
            var buf = [UInt8](repeating: 0, count: row * h), out: [UInt8] = []
            buf.withUnsafeMutableBytes {
                ctx.render(img, toBitmap: $0.baseAddress!, rowBytes: row, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .L8, colorSpace: nil)
            }
            out.reserveCapacity(w * h)
            for q in 0..<h { out += buf[(q * row)..<(q * row + w)] }
            return out
        }
    }
}

/// Reads one region's pictures. Crops must come from one queue, bodies from one queue.
final class PitchSight {
    let id: Int, from: Double, region: PitchRegion, size: CGSize, version: PitchVersion, fps: Double
    private let ctx = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
    private let mound: Gray, plate: Gray, corridor: Gray
    private let ballMin: Int, ballMax: Int
    private var turned = (x: 0.0, y: 0.0)
    private let request = PitchPose.request()
    private(set) lazy var watch = WatchSight(region: region, size: size)
    /// Pictures given to PitchNet so far. Of whoever reads them.
    var watched = 0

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

    /// Also what this version doesn't use, for the lab to keep.
    static var everything = false

    static func r3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }

    /// Every frame: the motion and the ball candidates.
    func crops(_ image: CIImage, _ t: Double, shift: (x: Double, y: Double), _ clock: SpeedClock) -> PitchFrame {
        var f = PitchFrame()
        f.t = t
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
        if version.quietBall || Self.everything {
            clock.time(.ballNoise) { f.quietBalls = corridor.quietBlobs(fps: fps, minArea: ballMin, maxArea: ballMax).map { $0.map(Self.r3) } }
        }
        return f
    }

    /// The bodies wanted in this frame.
    func bodies(_ image: CIImage, _ t: Double, pitcher: Bool, plate: Bool, shift: (x: Double, y: Double), _ clock: SpeedClock) -> PitchFrame {
        var f = PitchFrame()
        f.t = t
        f.shift = (Self.r3(shift.x), Self.r3(shift.y))
        func moved(_ r: CGRect) -> CGRect {
            CGRect(x: min(max(0, r.minX + shift.x), 1 - r.width), y: min(max(0, r.minY + shift.y), 1 - r.height), width: r.width, height: r.height)
        }
        if pitcher {
            clock.time(.pitcher) {
                f.pitcher = PitchPose.nearest(image, region: moved(region.mound), frame: size, request: request).map { $0.map(Self.r3) }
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

    private var other: Outline?, strange = 0
    /// The first picture of every view so far, and which one it's in.
    private var views: [(id: Int, first: Outline)] = []
    private(set) var view = 0

    /// True if the camera was moved so far, or zoomed, that the first picture isn't in this one any more: five looks in a row that don't match
    /// it but match each other, or two that match an earlier view. From then on that is the first picture.
    mutating func look(_ image: CIImage, _ ctx: CIContext) -> Bool {
        let e = image.extent
        guard e.width > 0, let small = ctx.createCGImage(image.transformed(by: CGAffineTransform(scaleX: 640 / e.width, y: 360 / e.height)),
                                                         from: CGRect(x: 0, y: 0, width: 640, height: 360)), let now = Outline(small) else { return false }
        guard let first else { self.first = now; views = [(0, now)]; seen = [(0, 0)]; return false }
        guard let m = first.moved(to: now), abs(m.0) < 0.3, abs(m.1) < 0.3 else {
            if let o = other, let d = o.moved(to: now), hypot(d.0, d.1) < 0.02 { strange += 1 } else { other = now; strange = 0 }
            if strange >= 1 {
                for (i, v) in views where i != view {
                    guard let m = v.moved(to: now), abs(m.0) < 0.3, abs(m.1) < 0.3 else { continue }
                    view = i; self.first = v; seen = [(m.0, m.1)]; other = nil; strange = 0
                    shift = hypot(m.0 * 16 / 9, m.1) > 0.01 ? (PitchMath.round(m.0, 4), PitchMath.round(m.1, 4)) : (0, 0)
                    return true
                }
            }
            guard strange >= 4 else { return false }
            view = views.last!.id + 1
            views.append((view, now))
            if views.count > 8 { views.remove(at: 1) }
            self.first = now; seen = [(0, 0)]; shift = (0, 0); other = nil; strange = 0
            return true
        }
        other = nil; strange = 0
        seen = seen.suffix(2) + [(m.0, m.1)]
        guard seen.count == 3 else { return false }
        // The median of three, so that one bad match doesn't count.
        let x = PitchMath.median(seen.map(\.x)), y = PitchMath.median(seen.map(\.y))
        guard abs(x) < 0.3, abs(y) < 0.3, hypot((x - shift.x) * 16 / 9, y - shift.y) > 0.01 else { return false }
        shift = (PitchMath.round(x, 4), PitchMath.round(y, 4))
        return false
    }
}

/// One game (or clip) being watched. Readings may be handed over from any queue; `advance` belongs to one.
final class PitchGame {
    let version: PitchVersion
    /// The pictures' size. Only `resize` changes it.
    private(set) var size: CGSize
    private var resized = false
    private let models: PitchModels, clock: SpeedClock
    private let lock = NSLock()

    // Handed over and not used yet. Under the lock.
    private var current: PitchSight?
    private var leaving: (sight: PitchSight, until: Double)?        // the last place, for the pitches before the change
    private var searched: [PlaceSight] = []
    private var reading: [Int] = []          // of them, those still followed
    private var looks: [(place: Int, f: PitchFrame)] = [], round = 0, began = 0.0      // of the search under way
    private var facing = 0                                                             // the camera's view, a new number for each
    private var turned = (x: 0.0, y: 0.0)
    private var newest = 0.0, fps = 30.0
    private var frames: [(sight: Int, f: PitchFrame)] = [], bodies: [(sight: Int, f: PitchFrame)] = []
    private var analysed: [(f: PitchSeen, t: Double, shift: (x: Double, y: Double))] = []
    private var crowds: [(t: Double, p: [CGRect], shift: (x: Double, y: Double))] = [], looking = true, crowdDue = 5.0
    private var pictures: [(sight: Int, t: Double, p: [[UInt8]])] = []
    private var samples: [Int16] = [], loudness: [Float] = [], soundFrom = 0       // from this 10 ms on

    // Only touched by the sound's queue and by the camera watch's.
    private var microphone: PitchMicrophone?, heard = 0
    private var watch = CameraWatch()
    private let watchCtx = CIContext(options: [.cacheIntermediates: false])

    // Only touched by `advance`.
    private var search: PitcherSearch
    private let detector: PitchDetector, told: PitchRegion?
    /// The video model, if it's to watch too. Set before the first frame.
    var net: PitchNet?
    /// The frames PitchNet gets: for each step the first one near its time, as when it was trained. A step whose frame was missed gets the next.
    func watches(_ s: PitchSight, at t: Double) -> Bool { net != nil && t - s.from >= Double(s.watched) / PitchNet.rate - 0.5 / s.fps }
    func watches(_ s: PlaceSight, at t: Double) -> Bool { net != nil && Self.shows && t - s.from >= Double(s.watched) / PitchNet.rate - 0.5 / s.fps }
    func add(watched p: [[UInt8]], at t: Double, from s: PlaceSight) {
        while watches(s, at: t) { s.watched += 1; locked { shown.append((s, t, p)) } }
    }
    /// Whether the video model also looks at the places the search follows.
    static var shows = true
    /// For the lab: keeps what it said of each place: when, said at, place, x, feet, height, how much.
    static var keeps = false
    private(set) var shownThere: [[Double]] = []
    private var shown: [(place: PlaceSight, t: Double, p: [[UInt8]])] = []
    func add(watched p: [[UInt8]], at t: Double, from s: PitchSight) {
        while watches(s, at: t) { s.watched += 1; add(pictures: p, at: t, from: s) }
    }
    var mix: PitchDetector.Mix { get { detector.mix } set { detector.mix = newValue; detector.keepsAll = true } }
    var judged: [[Double]] { detector.judged }
    /// Every sharp sound so far, timed by the game's clock.
    var sounds: [(t: Double, x: [Double])] { detector.sounds }
    var searchJudged: [String] { search.judged }
    /// What it said: for each place, from which second on, 15 numbers a second.
    var curves: [(from: Double, to: Double, v: [Float])] {
        used.indices.map { (used[$0].sight.from, $0 + 1 < used.count ? used[$0 + 1].sight.from : .infinity, used[$0].watch?.curve ?? []) }
    }
    private var used: [Used] = [], learned = 0, heardUntil = -1.0, hears = false
    private(set) var regions: [(t: Double, region: PitchRegion)] = []

    /// A place that was read, and what was read there.
    private struct Used {
        let sight: PitchSight, at: Int   // the camera's view
        var view: PitchView?             // while it's still read
        var frames: [PitchFrame] = [], bodies: [PitchFrame] = [], watch: PitchWatch?, told = 0
    }
    static let after = 3.0               // s: how long the last place is still read after a change
    /// s: what was read longer ago is forgotten. A place is learned for 10 minutes, so more is never used there.
    static let memory = 660.0
    private var forgotten = 0.0

    init(version: PitchVersion, models: PitchModels, size: CGSize, clock: SpeedClock, told: PitchRegion? = nil) {
        self.version = version; self.models = models; self.size = size; self.clock = clock; self.told = told
        search = PitcherSearch(delivery: models.mound, aspect: Double(size.width / size.height))
        detector = PitchDetector(version: version, models: models)
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    /// What to read the frame at t with: nothing until somebody could be the pitcher, two places just after a change.
    func sights(at t: Double) -> [PitchSight] {
        locked {
            if let l = leaving, t >= l.until { leaving = nil }
            return [leaving?.sight, current].compactMap { $0 }
        }
    }
    /// The places where the pitcher may be standing, to read as well while the search goes on.
    var places: [PlaceSight] { locked { reading.map { searched[$0] } } }
    /// The camera's movement so far.
    var shift: (x: Double, y: Double) { locked { turned } }

    /// The pictures have another size from now on: heat lowers the camera's resolution in the middle of a game. Everything known is in
    /// fractions of the picture and stays; only what reads the pictures is made anew. Call from the queue that asks for `sights`.
    func resize(_ s: CGSize) { locked { size = s; resized = true; current = nil; leaving = nil; searched = []; reading = [] } }

    /// A new frame has come, whatever will be read in it.
    func arrived(_ t: Double, fps f: Double) { locked { newest = max(newest, t); fps = f } }

    func add(frame f: PitchFrame, from s: PitchSight) { locked { frames.append((s.id, f)) } }
    func add(bodies f: PitchFrame, from s: PitchSight) { locked { bodies.append((s.id, f)) } }

    /// The small pictures at t, for PitchNet; asked for 15 times a second.
    func add(pictures p: [[UInt8]], at t: Double, from s: PitchSight) { locked { pictures.append((s.id, t, p)) } }

    /// Everybody seen in the whole picture at t.
    func add(people p: [CGRect], at t: Double, shift: (x: Double, y: Double)) { locked { crowds.append((t, p, shift)) } }
    /// Whether everybody should be looked for in this frame. True once for every time it's due.
    func wantsPeople(at t: Double) -> Bool {
        locked {
            guard PeopleSight.on, looking, t >= crowdDue else { return false }
            crowdDue = began + PeopleSight.after(t - began)
            return true
        }
    }
    private(set) var searching: Bool { get { locked { looking } } set { locked { looking = newValue } } }

    func add(place f: PitchFrame, from s: PlaceSight) { locked { if s.round == round { looks.append((s.index, f)) } } }

    /// A frame nobody had time to look at: the ball's path has a hole there.
    func missed(_ t: Double, from s: PitchSight) {
        var f = PitchFrame()
        f.t = t
        locked { frames.append((s.id, f)) }
    }

    func add(analysis f: FrameFeatures, at t: Double) { add(analysis: PitchSeen(f), at: t) }
    func add(analysis f: PitchSeen, at t: Double) { locked { analysed.append((f, t, turned)) } }

    /// Every 2 s.
    @discardableResult
    func look(_ image: CIImage) -> Bool {
        let new = clock.time(.camera) { watch.look(image, watchCtx) }
        move(watch.shift, view: watch.view)
        return new
    }
    /// view: another number when the camera looks at something else, and what was seen before doesn't say where the pitcher is.
    func move(_ s: (x: Double, y: Double), view v: Int = 0) { locked { turned = s; facing = v } }
    var view: Int { locked { facing } }

    /// Seconds without a call after which the place may be the wrong one.
    static var quiet = 300.0
    static var watchesCamera = true
    private var busyAt = 0.0, at = 0
    private var left: [Int: (search: PitcherSearch, region: PitchRegion)] = [:]        // views it knew the pitcher's place in
    private var here: [Used] { used.filter { $0.at == at } }
    /// When the search began again, and why.
    private(set) var again: [(t: Double, why: String)] = []

    /// The camera was moved. In a view it had before, the game goes on with the place it found there.
    private func turn(to v: Int, _ now: Double) {
        if search.settled, let r = here.last?.sight.region { left[at] = (search, r) }
        at = v
        guard let l = left[v] else { return searchAgain(now, keeping: nil, why: "the camera moved") }
        again.append((now, "the camera is back"))
        busyAt = now
        search = l.search
        locked { round += 1; looking = false; searched = []; reading = []; looks = []; current = nil; leaving = nil }
        begin(l.region, now)
    }

    /// Searches from the beginning. keeping: the place so far is read on until another is clearly a mound.
    private func searchAgain(_ now: Double, keeping r: PitchRegion?, why: String) {
        again.append((now, why))
        busyAt = now
        search = PitcherSearch(delivery: models.mound, aspect: Double(size.width / size.height), began: now, keeping: r)
        locked {
            round += 1; began = now; crowdDue = now + 5; looking = true
            searched = []; reading = []; looks = []
            if r == nil { current = nil; leaving = nil }
        }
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
        if !hears, let gap = locked({ loudness.isEmpty ? nil : soundFrom }) {      // the sound may begin later than the picture
            hears = true
            if gap > 0 { detector.add(samples: [Int16](repeating: 0, count: gap * 160), loudness: [Float](repeating: 0, count: gap)) }
        }
        for a in who {
            search.add(analysis: a.f.people, at: a.t, shift: a.shift)
            detector.add(a.t, umpire: a.f.umpire, batter: a.f.batter, catcher: a.f.catcher)
        }
        lock.lock()
        var f = frames.filter { $0.f.t <= now }, b = bodies.filter { $0.f.t <= now }, l = looks.filter { $0.f.t <= now }
        frames.removeAll { $0.f.t <= now }
        bodies.removeAll { $0.f.t <= now }
        looks.removeAll { $0.f.t <= now }
        let n = max(0, min(loudness.count, Int(now * 100) - soundFrom))
        let loud = Array(loudness.prefix(n)), pcm = Array(samples.prefix(n * 160))
        loudness.removeFirst(n); samples.removeFirst(n * 160); soundFrom += n
        lock.unlock()
        f.sort { $0.f.t < $1.f.t }
        b.sort { $0.f.t < $1.f.t }
        l.sort { $0.f.t < $1.f.t }
        for x in f { if let i = used.firstIndex(where: { $0.sight.id == x.sight }) { used[i].view?.add(x.f); used[i].frames.append(x.f) } }
        for x in b { if let i = used.firstIndex(where: { $0.sight.id == x.sight }) { used[i].view?.add(bodies: x.f); used[i].bodies.append(x.f) } }
        var video = 0.0
        if let net, Self.shows {
            let p = locked { () -> [(place: PlaceSight, t: Double, p: [[UInt8]])] in defer { shown.removeAll { $0.t <= now } }; return shown.filter { $0.t <= now } }
            let from = SpeedMachine.now
            for x in p where x.place.round == round {
                if x.place.seer == nil { x.place.seer = PitchWatch(net) }
                x.place.seer!.add(x.p)
                let c = x.place.seer!.curve
                while x.place.told < c.count {
                    let at = x.place.from + Double(x.place.told) / PitchNet.rate
                    if Self.keeps { shownThere.append([at, now, Double(100 * x.place.round + x.place.index), x.place.place.x, x.place.place.feet, x.place.place.height, Double(c[x.place.told])]) }
                    search.add(watched: at, Double(c[x.place.told]), place: x.place.index)
                    x.place.told += 1
                }
            }
            if !p.isEmpty { video += SpeedMachine.now - from; clock.add(.video, SpeedMachine.now - from) }
        }
        if net != nil {
            let p = locked { () -> [(sight: Int, t: Double, p: [[UInt8]])] in
                defer { pictures.removeAll { $0.t <= now } }
                return pictures.filter { $0.t <= now }
            }
            for x in p { if let i = used.firstIndex(where: { $0.sight.id == x.sight }) { let from = SpeedMachine.now; used[i].watch?.add(x.p); video += SpeedMachine.now - from; clock.add(.video, SpeedMachine.now - from) } }
            for i in used.indices {                              // a place speaks for the time it was the chosen one
                guard let v = used[i].watch?.curve else { continue }
                let until = i + 1 < used.count ? used[i + 1].sight.from : .infinity
                while used[i].told < v.count {
                    let t = used[i].sight.from + Double(used[i].told) / PitchNet.rate
                    if t < until { detector.add(watched: t, Double(v[used[i].told])) }
                    used[i].told += 1
                }
            }
        }
        let c = locked { () -> [(t: Double, p: [CGRect], shift: (x: Double, y: Double))] in defer { crowds.removeAll { $0.t <= now } }; return crowds.filter { $0.t <= now } }
        for x in c { search.add(people: x.p, at: x.t, shift: x.shift) }
        for x in l { search.add(x.f, place: x.place) }
        if n > 0 { detector.add(samples: pcm, loudness: loud) }
        if locked({ defer { resized = false }; return resized }) {
            follow(now)
            if !here.isEmpty, let r = regions.last?.region { begin(r, now) }
        }
        let calls = detector.step(now, last: last)
        if !calls.isEmpty || !search.settled { busyAt = now }
        if told == nil, !last {
            if Self.watchesCamera, view != at { turn(to: view, now) }
            else if now - busyAt >= Self.quiet, !here.isEmpty { searchAgain(now, keeping: regions.last?.region, why: "nothing happens") }
        }
        var spent = video
        for l in detector.lessonTimes.dropFirst(learned) where l.took > 0.0001 { clock.add(.learning, l.took); spent += l.took }
        learned = detector.lessonTimes.count
        if now >= search.next, !last {
            for e in detector.sounds where e.t > heardUntil { heardUntil = e.t; if models.pop.score(e.x) >= -2 { search.add(sound: e.t) } }
            let from = SpeedMachine.now
            let r = search.look()
            clock.add(.choosing, SpeedMachine.now - from)
            spent += SpeedMachine.now - from
            searching = !search.settled
            follow(now)
            if let r = told ?? r, here.isEmpty || regions.last.map({ !$0.region.isLike(r) }) ?? true { begin(r, now) }
        }
        if now >= forgotten + 30 { forgotten = now; forget(before: now - Self.memory, now) }
        clock.add(.deciding, SpeedMachine.now - from - spent)
        return calls
    }

    /// Someone to read each place the search follows.
    private func follow(_ now: Double) {
        let places = search.settled ? [] : search.following.map(\.place)
        locked { searched = places.enumerated().map { i, p in i < searched.count ? searched[i] : PlaceSight(index: i, place: p, from: now, round: round, size: size, region: search.around(p), fps: fps) }
            reading = places.indices.filter { search.following[$0].active } }
    }

    private func forget(before old: Double, _ now: Double) {
        for i in used.indices {
            used[i].frames.removeFirst(PitchMath.place(old, in: used[i].frames) { $0.t })
            used[i].bodies.removeFirst(PitchMath.place(old, in: used[i].bodies) { $0.t })
            // The lessons still in use hold on to theirs.
            if i + 1 < used.count, now > used[i + 1].sight.from + Self.after + PitchDetector.rule.wait + 5 { used[i].view = nil }
        }
        search.forget(before: old)
        for k in left.keys { left[k]!.search.forget(before: old) }
    }

    /// Starts reading another part of the picture. Of the time before, the detector gets what was read at the same place, or
    /// what following the place gave; the plate as it was read all along; and all the sound. Times go on.
    private func begin(_ r: PitchRegion, _ now: Double) {
        lock.lock()
        let s = PitchSight(id: (used.last?.sight.id ?? 0) + 1, from: max(now, newest), region: r, size: size, version: version, fps: fps)
        if let c = current { leaving = (c, s.from + Self.after) }
        current = s
        lock.unlock()
        let keep = PitchDetector.rule.history
        let same = keep ? here.filter { $0.sight.region.place.alike(r.place) && !($0.frames.isEmpty && $0.bodies.isEmpty) } : []
        let before = keep ? search.history(of: r.place) : nil
        let zero = max(now - Self.memory, min(s.from, same.map(\.sight.from).min() ?? s.from, before?.since ?? s.from))
        let v = PitchView(version: version, mound: r.mound, height: r.height, size: size, fps: s.fps, zero: zero)
        // In order of time: a place's own readings go before what following it gave, elsewhere only the plate counts.
        var rows: [(t: Double, body: Bool, followed: Bool, f: PitchFrame)] = []
        let own = same.map { ($0.sight.from, $0.frames.last?.t ?? $0.sight.from) }
        for f in before?.frames ?? [] {
            var f = f
            f.t += before!.since
            if f.t >= zero, !own.contains(where: { $0.0 <= f.t && f.t <= $0.1 }) { rows.append((f.t, true, true, f)) }
        }
        for u in here {
            let mine = u.sight.region.place.alike(r.place)
            for (list, body) in [(u.frames, false), (u.bodies, true)] {
                for f in list where f.t >= zero && f.t < s.from {
                    if mine { rows.append((f.t, body, false, f)); continue }
                    var g = PitchFrame()
                    g.t = f.t; g.global = f.global; g.shift = f.shift; g.plate = f.plate; g.bodies = f.bodies
                    if g.plate != nil || !g.bodies.isEmpty { rows.append((f.t, true, false, g)) }
                }
            }
        }
        for x in rows.enumerated().sorted(by: { ($0.element.t, $0.offset) < ($1.element.t, $1.offset) }).map(\.element) {
            if x.body { v.add(bodies: x.f, followed: x.followed) } else { v.add(x.f) }
        }
        detector.use(v, from: s.from)
        used.append(Used(sight: s, at: at, view: v, watch: net.map(PitchWatch.init)))
        regions.append((s.from, r))
    }
}
