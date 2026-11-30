import AVFoundation
import CoreImage
import Vision

/// Features extracted from one analysed frame. Logged to analysis.jsonl so the
/// thresholds can be tuned offline against the recorded video.
struct FrameFeatures: Codable {
    /// Host-clock time of the frame (seconds).
    var hostTime: Double
    /// Mean absolute luma change vs. the previous analysed wide frame (0...1), inside the ROI,
    /// after removing any change of overall brightness (exposure, clouds).
    var wideMotion: Double
    /// Fraction of grid cells in the ROI that changed noticeably (0...1).
    var wideActiveFraction: Double
    /// Same as wideMotion, for the tele camera (batter/pitcher close-up).
    var teleMotion: Double
    /// People detected in the wide frame.
    var people: Int
    /// People moving faster than `DirectorConfig.runnerSpeed`.
    var movers: Int
    /// Fastest tracked person speed, in body heights per second
    /// (frame-widths per second in recordings from older versions).
    var maxPersonSpeed: Double
    /// Overall brightness change removed before measuring motion (signed, 0...1 scale).
    /// nil in recordings from older versions.
    var brightnessShift: Double? = nil
    /// Most of the frame changed at once: camera shake, an exposure or focus jump. The director
    /// ignores these frames. nil in recordings from older versions.
    var globalChange: Bool? = nil
    /// Every person box and its tracked speed. Only logged when `FrameAnalyzer.recordBoxes` is on
    /// (DirectorLab, for its debug overlay); nil in the app's recordings.
    var personBoxes: [PersonBox]? = nil
    /// Learned home plate and mound, and which roles are on the field (see RoleClassifier).
    /// nil when role identification is off, and in recordings from older versions.
    var scene: SceneFeatures? = nil
    /// Where the zoom picture is estimated to sit in the wide frame (x, y, w, h, top-left origin) and how many
    /// people have been matched to learn it. Logged with `recordBoxes`; nil otherwise and in older files.
    var teleRegion: [Double]? = nil
    var teleSamples: Int? = nil
}

/// One detected person, for DirectorLab's debug overlay.
struct PersonBox: Codable {
    /// Tracker id: the same person keeps the same id from frame to frame.
    var id: Int
    /// Normalised box (0...1) in the analysed wide frame, top-left origin.
    var x: Double
    var y: Double
    var w: Double
    var h: Double
    /// Body heights per second; nil until the person has been tracked long enough to measure.
    var speed: Double?
    /// PlayerRole raw value ("P", "C", "U", "B", "R", "F"); nil when role identification is off.
    var role: String? = nil
    /// Body pose: knees bent like a catcher's.
    var crouched: Bool? = nil
    /// Body pose joints (BodyPose.jointNames order), x,y pairs, normalised, top-left origin; -1 = not seen.
    var joints: [Double]? = nil
    /// Detector confidence (0...1); nil in older files.
    var conf: Double? = nil
    /// Which detector found the person: "rect" (human rectangles), "pose" (body pose only),
    /// "zoom" (second pass on the plate area or mound), "tele" (the zoom camera's picture),
    /// "track" (not seen this frame, carried by the tracker); nil in older files.
    var src: String? = nil
}

/// Cheap frame-differencing motion detector on a downsampled luma grid.
final class MotionGrid {
    struct Result {
        /// Mean absolute change (0...1) after brightness compensation.
        var motion: Double = 0
        /// Fraction of cells that changed noticeably (0...1).
        var activeFraction: Double = 0
        /// Median signed change that was removed (0...1 scale, + = brighter).
        var brightnessShift: Double = 0
    }

    let columns: Int
    let rows: Int
    /// Rows of the grid (from the top) ignored, e.g. sky / backstop netting.
    var ignoreTopFraction: Double
    private var previous: [UInt8]?

    init(columns: Int = 96, rows: Int = 54, ignoreTopFraction: Double = 0.2) {
        self.columns = columns
        self.rows = rows
        self.ignoreTopFraction = ignoreTopFraction
    }

    func reset() { previous = nil }

    func update(with pixelBuffer: CVPixelBuffer, cellThreshold: Int = 14) -> Result {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(pixelBuffer) > 0,
              let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return Result() }

        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let ptr = base.assumingMemoryBound(to: UInt8.self)

        // Sample a 2x2 set of points per cell (fast; good enough for motion energy).
        var current = [UInt8](repeating: 0, count: columns * rows)
        let cellW = width / columns
        let cellH = height / rows
        for r in 0..<rows {
            let y0 = r * cellH
            for c in 0..<columns {
                let x0 = c * cellW
                let a = Int(ptr[(y0 + cellH / 4) * stride + x0 + cellW / 4])
                let b = Int(ptr[(y0 + cellH / 4) * stride + x0 + 3 * cellW / 4])
                let d = Int(ptr[(y0 + 3 * cellH / 4) * stride + x0 + cellW / 4])
                let e = Int(ptr[(y0 + 3 * cellH / 4) * stride + x0 + 3 * cellW / 4])
                current[r * columns + c] = UInt8((a + b + d + e) / 4)
            }
        }

        defer { previous = current }
        guard let previous else { return Result() }

        let firstRow = Int(Double(rows) * ignoreTopFraction)
        var diffs: [Int] = []
        diffs.reserveCapacity((rows - firstRow) * columns)
        for r in firstRow..<rows {
            for c in 0..<columns {
                let i = r * columns + c
                diffs.append(Int(current[i]) - Int(previous[i]))
            }
        }
        guard !diffs.isEmpty else { return Result() }

        // An exposure change or a cloud shifts every cell the same way: the median signed
        // change is that shift (a play only changes a minority of cells), so remove it.
        let shift = diffs.sorted()[diffs.count / 2]
        var sum = 0
        var active = 0
        for d in diffs {
            let diff = abs(d - shift)
            sum += diff
            if diff > cellThreshold { active += 1 }
        }
        let count = Double(diffs.count)
        return Result(motion: Double(sum) / count / 255.0, activeFraction: Double(active) / count,
                      brightnessShift: Double(shift) / 255.0)
    }
}

/// Tracks person boxes across analysed frames and measures how fast each one moves, in body
/// heights per second (the person's own box height), so a sprinting outfielder far away and a
/// runner near the plate read alike. Speeds are measured over ~0.4 s, not frame to frame,
/// so box jitter on small, distant people doesn't look like running.
///
/// Matching uses each track's predicted position (constant velocity over the speed window), so a
/// runner isn't lost between frames. A track that isn't matched keeps going on its prediction
/// ("coasting") for `maxCoast`, or for `occludedCoast` when it was still and is now behind a much
/// bigger person (the crouched catcher behind the umpire). Coasting tracks are reported in `coasting`.
final class PersonTracker {
    private struct Sample { var t: Double; var x: Double; var y: Double; var h: Double }
    private struct Track {
        var id: Int
        var history: [Sample]
        var lastSeen: Double
        /// Last matched box, Vision-normalised.
        var box: CGRect
        /// Frames matched so far; one-frame tracks aren't reported while coasting.
        var hits: Int
        /// Hidden behind a bigger person at the last update.
        var occluded = false
    }

    /// Speed is measured over this much history (seconds).
    var window: Double = 0.4
    /// Speed needs at least this much history (seconds), so brand-new tracks report nothing.
    var minSpan: Double = 0.25
    /// A track survives this long without a matching box (Vision missing a frame or two).
    var maxCoast: Double = 0.8
    /// A still person hidden behind a bigger one survives this long.
    var occludedCoast: Double = 4
    /// A still person hidden behind someone is matched again only within this many heights of where they hid.
    var occludedReach: Double = 1.5
    /// Tracks not matched this update, at their predicted box (Vision-normalised).
    private(set) var coasting: [(id: Int, box: CGRect)] = []

    private var tracks: [Track] = []
    private var nextID = 0

    /// `boxes` are Vision-normalised (origin bottom-left). `aspect` = frame width / height.
    /// Returns, for each box in order, its track id and its speed (nil while the track is too new).
    func update(boxes: [CGRect], time: Double, aspect: Double) -> [(id: Int, speed: Double?)] {
        // Work in frame-height units on both axes.
        let samples = boxes.map { Sample(t: time, x: Double($0.midX) * aspect, y: Double($0.midY), h: max(Double($0.height), 0.005)) }
        tracks.removeAll { time < $0.lastSeen || time - $0.lastSeen > ($0.occluded ? occludedCoast : maxCoast) }

        // Greedy one-to-one matching, closest pairs first, against where each track should be now.
        // A box can't jump further than the person could plausibly run since the track was last seen.
        var pairs: [(track: Int, box: Int, distance: Double)] = []
        for (ti, track) in tracks.enumerated() {
            guard let last = track.history.last else { continue }
            let dt = time - track.lastSeen
            let v = Self.velocity(of: track.history, minSpan: minSpan)
            let px = last.x + v.x * min(dt, 1), py = last.y + v.y * min(dt, 1)
            for (bi, s) in samples.enumerated() {
                let height = max(last.h, s.h)
                // Very different size: someone else. (Not tighter: boxes of one person from the box detector and
                // from a body pose differ by up to ~1.7x from one frame to the next.)
                guard min(last.h, s.h) / height > 0.5 else { continue }
                let d = hypot(s.x - px, s.y - py)
                // Someone hidden while standing still (the catcher behind the umpire) is found again where they
                // were hidden, not wherever a box turns up seconds later (the pitcher, when their own track lapses).
                let reach = track.occluded ? occludedReach : max(1.0, 8 * dt)
                if d <= height * reach { pairs.append((ti, bi, d)) }
            }
        }
        pairs.sort { $0.distance < $1.distance }
        var trackTaken = Set<Int>(), boxTaken = Set<Int>()
        var result = [(id: Int, speed: Double?)](repeating: (id: -1, speed: nil), count: samples.count)
        for p in pairs where !trackTaken.contains(p.track) && !boxTaken.contains(p.box) {
            trackTaken.insert(p.track)
            boxTaken.insert(p.box)
            tracks[p.track].history.append(samples[p.box])
            tracks[p.track].lastSeen = time
            tracks[p.track].box = boxes[p.box]
            tracks[p.track].hits += 1
            tracks[p.track].occluded = false
            tracks[p.track].history.removeAll { time - $0.t > window + 0.05 }
            result[p.box] = (id: tracks[p.track].id, speed: Self.speed(of: tracks[p.track].history, minSpan: minSpan))
        }

        // Unmatched tracks coast. Standing still behind someone bigger, they're hidden, not gone.
        coasting = []
        for ti in tracks.indices where !trackTaken.contains(ti) {
            let t = tracks[ti]
            let still = (Self.speed(of: t.history, minSpan: minSpan) ?? 0) < 0.6
            // Much smaller than whoever covers them: a crouched catcher behind the umpire, not a batter
            // who walked off past them.
            tracks[ti].occluded = still && boxes.contains { b in
                t.box.height < b.height * 0.75 && PersonTracker.covered(t.box, by: b) > 0.5
            }
            if t.hits >= 3 { coasting.append((id: t.id, box: t.box)) }
        }

        for (bi, s) in samples.enumerated() where !boxTaken.contains(bi) {
            tracks.append(Track(id: nextID, history: [s], lastSeen: time, box: boxes[bi], hits: 1))
            result[bi] = (id: nextID, speed: nil)
            nextID += 1
        }
        return result
    }

    /// Share of `a`'s area inside `b`.
    static func covered(_ a: CGRect, by b: CGRect) -> Double {
        let i = a.intersection(b)
        guard !i.isNull, a.width * a.height > 0 else { return 0 }
        return Double(i.width * i.height / (a.width * a.height))
    }

    private static func velocity(of history: [Sample], minSpan: Double) -> (x: Double, y: Double) {
        guard let first = history.first, let last = history.last, last.t - first.t >= minSpan else { return (0, 0) }
        return ((last.x - first.x) / (last.t - first.t), (last.y - first.y) / (last.t - first.t))
    }

    private static func speed(of history: [Sample], minSpan: Double) -> Double? {
        guard let first = history.first, let last = history.last, last.t - first.t >= minSpan else { return nil }
        let meanHeight = history.reduce(0) { $0 + $1.h } / Double(history.count)
        return hypot(last.x - first.x, last.y - first.y) / (last.t - first.t) / meanHeight
    }

    func reset() { tracks = []; nextID = 0; coasting = [] }
}

/// Runs Vision + motion analysis on throttled frames from both cameras, off the capture queue.
final class FrameAnalyzer {
    private let queue = DispatchQueue(label: "baseballcam.analysis", qos: .userInitiated)
    private let wideGrid = MotionGrid()
    private let teleGrid = MotionGrid(columns: 48, rows: 27, ignoreTopFraction: 0)
    private let tracker = PersonTracker()
    private let humanRequest: VNDetectHumanRectanglesRequest = {
        let r = VNDetectHumanRectanglesRequest()
        r.upperBodyOnly = false
        return r
    }()
    private let poseRequest = VNDetectHumanBodyPoseRequest()
    private let roles = RoleClassifier()

    private let lock = NSLock()
    private var busy = false
    private var lastWideAnalysis: Double = 0
    private var lastTeleAnalysis: Double = 0
    private var latestTeleMotion: Double = 0
    /// The newest zoom-camera frame and its time, for person detection (only while `teleDetect` is on).
    private var latestTele: (buffer: CVPixelBuffer, time: Double?)?
    private var teleView = TeleView()
    private var wideFrames = 0

    /// Where the zoom picture sits in the wide frame, roughly (top-left origin, see
    /// `TeleView.nominalRegion`); nil when unknown, which turns zoom-picture detection off.
    var teleNominal: CGRect? {
        get { lock.lock(); defer { lock.unlock() }; return pendingTeleNominal }
        set { lock.lock(); pendingTeleNominal = newValue; lock.unlock() }
    }
    private var pendingTeleNominal: CGRect?

    var config: DirectorConfig
    /// Also log every person box (`FrameFeatures.personBoxes`). DirectorLab turns this on for its
    /// debug overlay; the app leaves it off to keep analysis.jsonl small.
    var recordBoxes = false
    /// Called on the analysis queue with each new feature set.
    var onFeatures: ((FrameFeatures) -> Void)?

    init(config: DirectorConfig) {
        self.config = config
    }

    /// Call from the capture data queue for every frame; frames are throttled and
    /// dropped when the analyser is still busy, so this never blocks capture.
    func submit(_ sampleBuffer: CMSampleBuffer, role: CameraRole) {
        let t = sampleBuffer.presentationTimeStamp.seconds
        let interval = 1.0 / config.analysisFPS

        lock.lock()
        switch role {
        case .wide:
            guard !busy, t - lastWideAnalysis >= interval else { lock.unlock(); return }
            busy = true
            lastWideAnalysis = t
        case .tele:
            // Tele motion is cheap; computed inline at the same rate.
            guard t - lastTeleAnalysis >= interval else { lock.unlock(); return }
            lastTeleAnalysis = t
        }
        lock.unlock()

        guard let pixelBuffer = sampleBuffer.imageBuffer else {
            if role == .wide { lock.lock(); busy = false; lock.unlock() }
            return
        }

        if role == .tele {
            queue.async { self.updateTeleMotion(pixelBuffer, time: t) }
            return
        }

        queue.async {
            defer { self.lock.lock(); self.busy = false; self.lock.unlock() }
            let features = self.analyzeWideFrame(pixelBuffer, time: t)
            self.onFeatures?(features)
        }
    }

    func reset() {
        queue.async {
            self.latestTele = nil
            self.wideGrid.reset()
            self.teleGrid.reset()
            self.tracker.reset()
            self.roles.reset()
        }
    }

    // MARK: - Synchronous API (also used by the DirectorLab Mac tool to replay video files)

    /// Updates the tele motion value that the next wide analysis reports, and keeps the frame for
    /// person detection.
    func updateTeleMotion(_ pixelBuffer: CVPixelBuffer, time: Double? = nil) {
        let motion = teleGrid.update(with: pixelBuffer).motion
        lock.lock()
        latestTeleMotion = motion
        latestTele = config.teleDetect ? (pixelBuffer, time) : nil
        lock.unlock()
    }

    /// Analyses one wide frame (NV12 / 420f pixel buffer, upright) and returns its features.
    func analyzeWideFrame(_ pixelBuffer: CVPixelBuffer, time: Double) -> FrameFeatures {
        wideGrid.ignoreTopFraction = config.ignoreTopFraction
        let grid = wideGrid.update(with: pixelBuffer)
        // Most of the picture changed at once: the camera was moved or bumped, or the video cut to another
        // shot. What was learned about the field and who is where no longer holds: start again.
        if grid.activeFraction > config.globalChangeFraction {
            tracker.reset()
            roles.reset()
        }

        let w = Double(CVPixelBufferGetWidth(pixelBuffer))
        let h = Double(CVPixelBufferGetHeight(pixelBuffer))
        let aspect = w / max(h, 1)
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)

        // People. Vision shrinks its input, so on the whole 16:9 frame it misses most people; detecting
        // on crops finds them (see DirectorConfig.personTiles / plateZoom). Regions are Vision-normalised.
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let top = 1 - config.ignoreTopFraction
        var detections: [Detection] = []
        wideFrames += 1
        let tilesNow = (wideFrames - 1) % max(config.wideTileEvery, 1) == 0
        if config.personTiles {
            if tilesNow {
                // Someone on the seam is cut by one half's inner edge; the other half sees them whole.
                detections += detectPeople(in: image, region: CGRect(x: 0, y: 0, width: 0.55, height: top), source: "rect")
                    .filter { $0.box.maxX < 0.545 }
                detections += detectPeople(in: image, region: CGRect(x: 0.45, y: 0, width: 0.55, height: top), source: "rect")
                    .filter { $0.box.minX > 0.455 }
            }
        } else {
            detections += detectPeople(in: image, region: unit, source: "rect")
        }

        // The zoom camera: the same people bigger and sharper (usually the mound and the pitcher, seen from
        // behind the plate). Its boxes are placed in the wide frame where TeleView says its picture sits.
        lock.lock(); let tele = latestTele; teleView.nominal = pendingTeleNominal; lock.unlock()
        var teleRegion: CGRect?
        var teleImage: CIImage?
        var teleFound: [Detection] = []
        var teleEstimate: CGRect?
        if config.teleDetect, let tele, let region = teleView.region {
            let img = CIImage(cvPixelBuffer: tele.buffer)
            teleFound = detectPeople(in: img, region: unit, source: "tele", mapTo: region)
            teleEstimate = region
            // Until people seen by both cameras have confirmed where the zoom picture is, its boxes could land
            // on the wrong person: it only learns, and the crops below run as without it.
            if teleView.isLearned {
                // People cut by the zoom picture's edge: the wide camera sees them whole.
                let inside = region.insetBy(dx: 0.005 * region.width, dy: 0.005 * region.height)
                detections += teleFound.filter { inside.contains($0.box) }
                teleRegion = region
                teleImage = img
            }
        }
        /// Most of `crop` is inside the zoom picture, which shows it in more detail.
        func shownByTele(_ crop: CGRect, _ fraction: Double) -> Bool {
            guard let teleRegion else { return false }
            let i = crop.intersection(teleRegion)
            return !i.isNull && Double(i.width * i.height) >= fraction * Double(crop.width * crop.height)
        }

        var poseRegion = unit
        var poseImage = image
        var poseCrop = unit
        if config.plateZoom, let zoom = plateZoomRegion(aspect: aspect) {
            if let teleRegion, let teleImage, shownByTele(zoom, 0.9) {
                poseImage = teleImage
                poseRegion = teleRegion
            } else {
                detections += detectPeople(in: image, region: zoom, source: "zoom")
                poseRegion = zoom
                poseCrop = zoom
            }
            // The pitcher's patch (from just above their head to their feet, a stride either side) inside
            // the zoom picture: the mound crop adds nothing.
            let pitcherInTele: Bool = {
                guard let m = roles.mound, roles.moundSamples >= 10, roles.moundHeight > 0 else { return false }
                let h = roles.moundHeight, w = h / aspect
                return shownByTele(CGRect(x: Double(m.x) - w, y: 1 - Double(m.y) - 0.1 * h, width: 2 * w, height: 1.4 * h), 0.99)
            }()
            if !pitcherInTele, let mound = moundZoomRegion(aspect: aspect), !shownByTele(mound, 0.6) {
                detections += detectPeople(in: image, region: mound, source: "zoom")
            }
        }
        // Where the zoom picture is, from people both cameras saw at the same moment (they move).
        if let tele, let region = teleEstimate, abs((tele.time ?? time) - time) < 0.04 {
            teleView.learn(tele: teleFound.map { Self.fromFrame($0.box, to: region) },
                           wide: detections.filter { $0.source == "rect" || $0.source == "zoom" }.map(\.box))
        }
        detections = Self.suppressOverlaps(detections
            .filter { $0.confidence >= config.personMinConfidence && $0.box.midY < top })

        var poses: [BodyPose] = []
        if config.identifyRoles {
            poses = detectPoses(in: poseImage, crop: poseImage === image ? poseCrop : unit, mapTo: poseRegion, aspect: aspect)
            // A body pose nobody's box explains is a person the box detector missed.
            for pose in poses where !Self.explained(pose, by: detections.map(\.box)) {
                // Only where no box is already: a pose spread over two people would duplicate them.
                if let box = Self.box(around: pose), box.midY < top,
                   !detections.contains(where: { Self.overlap($0.box, box) > 0.3 }) {
                    detections.append(Detection(box: box, confidence: 0, source: "pose"))
                }
            }
        }
        let boxes = detections.map(\.box)

        let tracked = tracker.update(boxes: boxes, time: time, aspect: aspect)
        // Someone far taller than the plate group (the nearest players) is in front of the camera, not on
        // the field: their walking past isn't anyone running.
        let nearCamera = config.useRoles && roles.plateSamples >= RoleClassifier.samplesNeeded && roles.plateHeight > 0
            ? config.nearCameraFactor * roles.plateHeight : .infinity
        let playerSpeeds = zip(boxes, tracked).filter { Double($0.0.height) < nearCamera }.compactMap { $0.1.speed }

        // Who is who: pose per box, then roles. People the tracker is carrying through a short gap or
        // while hidden behind someone (the catcher behind the umpire) count too, at their last box.
        // Someone cut off by the bottom of the frame (the umpire, with the camera right behind them) gets
        // their full height estimated, so their feet, size and stance aren't misread.
        var people = zip(boxes, tracked).map { box, track in
            PersonObservation(id: track.id, box: Self.uncut(CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height),
                                                            aspect: aspect),
                              speed: track.speed, pose: nil)
        }
        for c in tracker.coasting {
            people.append(PersonObservation(id: c.id, box: CGRect(x: c.box.minX, y: 1 - c.box.maxY, width: c.box.width, height: c.box.height),
                                            speed: 0, pose: nil))
            detections.append(Detection(box: c.box, confidence: 0, source: "track"))
        }
        let confidences = detections.map(\.confidence)
        var playerRoles: [PlayerRole]?
        var scene: SceneFeatures?
        if config.identifyRoles {
            Self.attach(poses, to: &people)
            let r = roles.classify(people, time: time, aspect: aspect, runnerSpeed: config.runnerSpeed)
            playerRoles = r
            scene = roles.scene(people, roles: r)
        }

        func round4(_ v: CGFloat) -> Double { (Double(v) * 10_000).rounded() / 10_000 }
        let personBoxes: [PersonBox]? = recordBoxes ? people.enumerated().map { i, p in
            PersonBox(id: p.id, x: round4(p.box.minX), y: round4(p.box.minY), w: round4(p.box.width), h: round4(p.box.height),
                      speed: p.speed.map { ($0 * 100).rounded() / 100 },
                      role: playerRoles?[i].rawValue, crouched: p.pose.map { $0.crouched },
                      joints: p.pose.map { $0.joints.map { ($0 * 1000).rounded() / 1000 } },
                      conf: (confidences[i] * 100).rounded() / 100, src: detections[i].source)
        } : nil

        lock.lock()
        let teleMotion = latestTeleMotion
        lock.unlock()

        let features = FrameFeatures(
            hostTime: time,
            wideMotion: grid.motion,
            wideActiveFraction: grid.activeFraction,
            teleMotion: teleMotion,
            people: boxes.count,
            movers: playerSpeeds.filter { $0 >= config.runnerSpeed }.count,
            maxPersonSpeed: playerSpeeds.max() ?? 0,
            brightnessShift: grid.brightnessShift,
            globalChange: grid.activeFraction > config.globalChangeFraction,
            personBoxes: personBoxes,
            scene: scene,
            teleRegion: recordBoxes ? teleRegion.map { r in
                [r.minX, 1 - r.maxY, r.width, r.height].map { (Double($0) * 10_000).rounded() / 10_000 }
            } : nil,
            teleSamples: recordBoxes && teleRegion != nil ? teleView.samples : nil
        )
        return features
    }

    // MARK: - Detection

    struct Detection {
        /// Vision-normalised (origin bottom-left), whole frame.
        var box: CGRect
        var confidence: Double
        /// "rect", "zoom", "tele" or "pose" (see PersonBox.src).
        var source: String
    }

    /// The image cropped to `region` (Vision-normalised), with its origin at zero.
    private static func crop(_ image: CIImage, to region: CGRect) -> CIImage {
        let e = image.extent
        let r = CGRect(x: e.minX + region.minX * e.width, y: e.minY + region.minY * e.height,
                       width: region.width * e.width, height: region.height * e.height).integral
        return image.cropped(to: r).transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY))
    }

    /// From region-normalised to frame-normalised (both bottom-left origin).
    private static func toFrame(_ b: CGRect, from region: CGRect) -> CGRect {
        CGRect(x: region.minX + b.minX * region.width, y: region.minY + b.minY * region.height,
               width: b.width * region.width, height: b.height * region.height)
    }

    /// From frame-normalised to region-normalised (both bottom-left origin).
    private static func fromFrame(_ b: CGRect, to region: CGRect) -> CGRect {
        CGRect(x: (b.minX - region.minX) / region.width, y: (b.minY - region.minY) / region.height,
               width: b.width / region.width, height: b.height / region.height)
    }

    /// People in `region` of `image`, as wide-frame boxes. `mapTo` is where that region sits in the wide
    /// frame: the region itself for a crop of the wide frame, TeleView's estimate for the zoom picture.
    private func detectPeople(in image: CIImage, region: CGRect, source: String, mapTo: CGRect? = nil) -> [Detection] {
        let handler = VNImageRequestHandler(ciImage: Self.crop(image, to: region), orientation: .up, options: [:])
        guard (try? handler.perform([humanRequest])) != nil else { return [] } // failure = nobody
        return (humanRequest.results ?? []).map {
            Detection(box: Self.toFrame($0.boundingBox, from: mapTo ?? region), confidence: Double($0.confidence), source: source)
        }
    }

    private func detectPoses(in image: CIImage, crop: CGRect, mapTo: CGRect, aspect: Double) -> [BodyPose] {
        let handler = VNImageRequestHandler(ciImage: Self.crop(image, to: crop), orientation: .up, options: [:])
        guard (try? handler.perform([poseRequest])) != nil else { return [] }
        return (poseRequest.results ?? []).compactMap { Self.bodyPose($0, region: mapTo, aspect: aspect) }
    }

    /// A ~4:3 crop (Vision-normalised) centred on a point given top-left-normalised, `height` tall.
    private static func crop(centre: CGPoint, height: Double, aspect: Double) -> CGRect {
        let h = min(max(height, 0.12), 1), w = min(h * 4 / 3 / aspect, 1)
        let x = min(max(Double(centre.x) - w / 2, 0), 1 - w)
        let top = min(max(Double(centre.y) - h / 2, 0), 1 - h)
        return CGRect(x: x, y: 1 - top - h, width: w, height: h)
    }

    /// Around the learned plate: the batter, catcher and umpire, sized from the plate group's learned
    /// height so it fits any zoom or camera distance. nil until the plate is learned.
    private func plateZoomRegion(aspect: Double) -> CGRect? {
        guard let plate = roles.plate, roles.plateSamples >= 10, roles.plateHeight > 0 else { return nil }
        let h = roles.plateHeight // a standing person at the plate
        return Self.crop(centre: CGPoint(x: Double(plate.x), y: Double(plate.y) - 0.3 * h), height: 2.6 * h, aspect: aspect)
    }

    private var moundScan = 0

    /// Around the mound, where the pitcher is small (far away). Once the mound is learned, a crop about
    /// six pitcher-heights tall on it. Before that, the line above the plate where the mound must be is
    /// scanned, one crop per frame, at three scales: how small the pitcher looks next to the plate group
    /// depends on the lens and how far behind the plate the camera is (≈1/3 from close behind a backstop,
    /// ≈1/10 with a wide-angle lens right behind the catcher).
    private func moundZoomRegion(aspect: Double) -> CGRect? {
        guard let plate = roles.plate, roles.plateSamples >= 10, roles.plateHeight > 0 else { return nil }
        if let mound = roles.mound, roles.moundSamples >= 10, roles.moundHeight > 0 {
            return Self.crop(centre: CGPoint(x: Double(mound.x), y: Double(mound.y) - 0.5 * roles.moundHeight),
                             height: 6 * roles.moundHeight, aspect: aspect)
        }
        let h = roles.plateHeight
        let topLimit = config.ignoreTopFraction
        var regions: [(y: Double, height: Double)] = []
        for scale in [1.8, 0.9, 0.45] {
            let height = scale * h
            // Centres from just above the plate group up to the top of the field, half a crop apart.
            var y = Double(plate.y) - 0.5 * h - height / 2
            while y - height / 2 > topLimit - height / 2 && regions.count < 24 {
                regions.append((y, height))
                y -= height / 2
            }
        }
        guard !regions.isEmpty else { return nil }
        moundScan = (moundScan + 1) % regions.count
        let r = regions[moundScan]
        return Self.crop(centre: CGPoint(x: Double(plate.x), y: r.y), height: r.height, aspect: aspect)
    }

    /// Non-maximum suppression across tiles and passes: of two boxes that are mostly the same person,
    /// keep the more confident.
    static func suppressOverlaps(_ detections: [Detection]) -> [Detection] {
        var kept: [Detection] = []
        for d in detections.sorted(by: { $0.confidence > $1.confidence }) {
            let duplicate = kept.contains { k in
                let i = k.box.intersection(d.box)
                guard !i.isNull else { return false }
                let inter = Double(i.width * i.height)
                let areaK = Double(k.box.width * k.box.height), areaD = Double(d.box.width * d.box.height)
                let smaller = min(areaK, areaD), union = areaK + areaD - inter
                // One box inside a similar-sized one is the same person (a tile cut them); a small box
                // inside a big one can be someone further away (the pitcher behind the batter).
                return inter / max(union, 1e-9) > 0.5 || (inter / max(smaller, 1e-9) > 0.8 && smaller / max(areaK, areaD) > 0.4)
            }
            if !duplicate { kept.append(d) }
        }
        return kept
    }

    /// A box (top-left origin) cut off by the bottom of the frame, extended down to a standing person's
    /// usual shape (about 2.4 times as tall as wide); other boxes unchanged. The result can reach below
    /// the frame (y > 1).
    static func uncut(_ box: CGRect, aspect: Double) -> CGRect {
        guard box.maxY > 0.985 else { return box }
        let fullHeight = max(Double(box.height), 2.4 * Double(box.width) * aspect)
        return CGRect(x: box.minX, y: box.minY, width: box.width, height: CGFloat(fullHeight))
    }

    /// Intersection over the smaller box's area.
    static func overlap(_ a: CGRect, _ b: CGRect) -> Double {
        let i = a.intersection(b)
        guard !i.isNull else { return 0 }
        return Double(i.width * i.height) / max(Double(min(a.width * a.height, b.width * b.height)), 1e-9)
    }

    /// Visible joints of a pose, Vision-normalised (bottom-left origin).
    private static func points(_ pose: BodyPose) -> [CGPoint] {
        stride(from: 0, to: pose.joints.count, by: 2).compactMap { i in
            pose.joints[i] >= 0 ? CGPoint(x: pose.joints[i], y: 1 - pose.joints[i + 1]) : nil
        }
    }

    /// Most of the pose's joints fall inside one of the boxes (Vision-normalised).
    private static func explained(_ pose: BodyPose, by boxes: [CGRect]) -> Bool {
        let pts = points(pose)
        return boxes.contains { b in pts.filter { b.insetBy(dx: -0.01, dy: -0.01).contains($0) }.count * 2 >= pts.count }
    }

    /// A person box from a pose (Vision-normalised): the joints' extent, plus the head above the nose
    /// and the feet below the ankles. nil for poses too sparse to trust.
    private static func box(around pose: BodyPose) -> CGRect? {
        let pts = points(pose)
        guard pts.count >= 8, let minX = pts.map(\.x).min(), let maxX = pts.map(\.x).max(),
              let minY = pts.map(\.y).min(), let maxY = pts.map(\.y).max() else { return nil }
        let height = maxY - minY
        guard height > 0.02 else { return nil }
        let padX = max(0.25 * height * 0.3, (maxX - minX) * 0.15)
        return CGRect(x: minX - padX, y: minY - 0.06 * height, width: maxX - minX + 2 * padX, height: height * 1.2)
    }

    // MARK: - Body pose

    /// Gives each person the body pose whose joints fall mostly inside their box.
    private static func attach(_ poses: [BodyPose], to people: inout [PersonObservation]) {
        var taken = Set<Int>()
        for pose in poses {
            var points: [CGPoint] = []
            for i in stride(from: 0, to: pose.joints.count, by: 2) where pose.joints[i] >= 0 {
                points.append(CGPoint(x: pose.joints[i], y: pose.joints[i + 1]))
            }
            guard points.count >= 4 else { continue }
            var best: (index: Int, inside: Int)?
            for (i, p) in people.enumerated() where !taken.contains(i) {
                let inside = points.filter { p.box.insetBy(dx: -0.01, dy: -0.01).contains($0) }.count
                if inside * 2 >= points.count, inside > (best?.inside ?? 0) { best = (index: i, inside: inside) }
            }
            if let best {
                people[best.index].pose = pose
                taken.insert(best.index)
            }
        }
    }

    /// `region`: where the pose request ran (Vision-normalised); joints come out frame-normalised.
    private static func bodyPose(_ obs: VNHumanBodyPoseObservation, region: CGRect, aspect: Double) -> BodyPose? {
        guard let points = try? obs.recognizedPoints(.all) else { return nil }
        typealias J = VNHumanBodyPoseObservation.JointName
        /// Top-left origin, normalised to the whole frame.
        func p(_ j: J) -> CGPoint? {
            guard let r = points[j], r.confidence > 0.3 else { return nil }
            return CGPoint(x: region.minX + r.location.x * region.width, y: 1 - (region.minY + r.location.y * region.height))
        }
        let order: [J] = [.nose, .neck, .rightShoulder, .rightElbow, .rightWrist, .leftShoulder, .leftElbow, .leftWrist,
                          .root, .rightHip, .rightKnee, .rightAnkle, .leftHip, .leftKnee, .leftAnkle]
        var joints: [Double] = []
        for j in order {
            if let q = p(j) { joints += [Double(q.x), Double(q.y)] } else { joints += [-1, -1] }
        }

        /// Angle at `b` between a and c, in degrees, with x scaled so angles are true to life.
        func angle(_ a: CGPoint?, _ b: CGPoint?, _ c: CGPoint?) -> Double? {
            guard let a, let b, let c else { return nil }
            let v1 = (x: Double(a.x - b.x) * aspect, y: Double(a.y - b.y))
            let v2 = (x: Double(c.x - b.x) * aspect, y: Double(c.y - b.y))
            let n = hypot(v1.x, v1.y) * hypot(v2.x, v2.y)
            guard n > 0 else { return nil }
            return acos(max(-1, min(1, (v1.x * v2.x + v1.y * v2.y) / n))) * 180 / .pi
        }
        let knees = [angle(p(.rightHip), p(.rightKnee), p(.rightAnkle)), angle(p(.leftHip), p(.leftKnee), p(.leftAnkle))]
            .compactMap { $0 }

        // Hands together at chest height or above (y grows downwards).
        var handsHigh = false
        if let lw = p(.leftWrist), let rw = p(.rightWrist), let neck = p(.neck), let root = p(.root) {
            let torso = Double(root.y - neck.y)
            let chest = Double(neck.y) + 0.4 * torso
            let together = hypot(Double(lw.x - rw.x) * aspect, Double(lw.y - rw.y)) < 0.6 * torso
            handsHigh = torso > 0 && together && Double(max(lw.y, rw.y)) < chest
        }
        return BodyPose(kneeAngle: knees.min(), handsHigh: handsHigh, joints: joints)
    }
}
