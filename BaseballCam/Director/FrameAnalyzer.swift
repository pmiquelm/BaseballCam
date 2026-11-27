import AVFoundation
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
final class PersonTracker {
    private struct Sample { var t: Double; var x: Double; var y: Double; var h: Double }
    private struct Track { var id: Int; var history: [Sample]; var lastSeen: Double }

    /// Speed is measured over this much history (seconds).
    var window: Double = 0.4
    /// Speed needs at least this much history (seconds), so brand-new tracks report nothing.
    var minSpan: Double = 0.25
    /// A track survives this long without a matching box (Vision missing a frame or two).
    var maxCoast: Double = 0.4

    private var tracks: [Track] = []
    private var nextID = 0

    /// `boxes` are Vision-normalised (origin bottom-left). `aspect` = frame width / height.
    /// Returns, for each box in order, its track id and its speed (nil while the track is too new).
    func update(boxes: [CGRect], time: Double, aspect: Double) -> [(id: Int, speed: Double?)] {
        // Work in frame-height units on both axes.
        let samples = boxes.map { Sample(t: time, x: Double($0.midX) * aspect, y: Double($0.midY), h: max(Double($0.height), 0.005)) }
        tracks.removeAll { time - $0.lastSeen > maxCoast || time < $0.lastSeen }

        // Greedy one-to-one matching, closest pairs first. A box can't jump further than the
        // person could plausibly run since the track was last seen.
        var pairs: [(track: Int, box: Int, distance: Double)] = []
        for (ti, track) in tracks.enumerated() {
            guard let last = track.history.last else { continue }
            let dt = time - track.lastSeen
            for (bi, s) in samples.enumerated() {
                let height = max(last.h, s.h)
                guard min(last.h, s.h) / height > 0.5 else { continue } // very different size: someone else
                let d = hypot(s.x - last.x, s.y - last.y)
                if d <= height * max(1.0, 8 * dt) { pairs.append((ti, bi, d)) }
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
            tracks[p.track].history.removeAll { time - $0.t > window + 0.05 }
            result[p.box] = (id: tracks[p.track].id, speed: Self.speed(of: tracks[p.track].history, minSpan: minSpan))
        }
        for (bi, s) in samples.enumerated() where !boxTaken.contains(bi) {
            tracks.append(Track(id: nextID, history: [s], lastSeen: time))
            result[bi] = (id: nextID, speed: nil)
            nextID += 1
        }
        return result
    }

    private static func speed(of history: [Sample], minSpan: Double) -> Double? {
        guard let first = history.first, let last = history.last, last.t - first.t >= minSpan else { return nil }
        let meanHeight = history.reduce(0) { $0 + $1.h } / Double(history.count)
        return hypot(last.x - first.x, last.y - first.y) / (last.t - first.t) / meanHeight
    }

    func reset() { tracks = []; nextID = 0 }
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
            queue.async { self.updateTeleMotion(pixelBuffer) }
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
            self.wideGrid.reset()
            self.teleGrid.reset()
            self.tracker.reset()
            self.roles.reset()
        }
    }

    // MARK: - Synchronous API (also used by the DirectorLab Mac tool to replay video files)

    /// Updates the tele motion value that the next wide analysis reports.
    func updateTeleMotion(_ pixelBuffer: CVPixelBuffer) {
        let motion = teleGrid.update(with: pixelBuffer).motion
        lock.lock(); latestTeleMotion = motion; lock.unlock()
    }

    /// Analyses one wide frame (NV12 / 420f pixel buffer, upright) and returns its features.
    func analyzeWideFrame(_ pixelBuffer: CVPixelBuffer, time: Double) -> FrameFeatures {
        wideGrid.ignoreTopFraction = config.ignoreTopFraction
        let grid = wideGrid.update(with: pixelBuffer)

        var boxes: [CGRect] = []
        var poseObservations: [VNHumanBodyPoseObservation] = []
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        do {
            try handler.perform(config.identifyRoles ? [humanRequest, poseRequest] : [humanRequest])
            boxes = (humanRequest.results ?? [])
                .filter { $0.confidence > 0.3 }
                .map(\.boundingBox)
                // Ignore detections in the top band (stands) — Vision y is bottom-up.
                .filter { $0.midY < 1 - config.ignoreTopFraction }
            if config.identifyRoles { poseObservations = poseRequest.results ?? [] }
        } catch {
            // Vision failure just means "no people" for this frame.
        }

        let w = Double(CVPixelBufferGetWidth(pixelBuffer))
        let h = Double(CVPixelBufferGetHeight(pixelBuffer))
        let aspect = w / max(h, 1)
        let tracked = tracker.update(boxes: boxes, time: time, aspect: aspect)
        let speeds = tracked.compactMap { $0.speed }

        // Who is who: pose per box, then roles.
        var people = zip(boxes, tracked).map { box, track in
            PersonObservation(id: track.id, box: CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height),
                              speed: track.speed, pose: nil)
        }
        var playerRoles: [PlayerRole]?
        var scene: SceneFeatures?
        if config.identifyRoles {
            Self.attach(poseObservations, to: &people, aspect: aspect)
            let r = roles.classify(people, time: time, aspect: aspect, runnerSpeed: config.runnerSpeed)
            playerRoles = r
            scene = roles.scene(people, roles: r)
        }

        func round4(_ v: CGFloat) -> Double { (Double(v) * 10_000).rounded() / 10_000 }
        let personBoxes: [PersonBox]? = recordBoxes ? people.enumerated().map { i, p in
            PersonBox(id: p.id, x: round4(p.box.minX), y: round4(p.box.minY), w: round4(p.box.width), h: round4(p.box.height),
                      speed: p.speed.map { ($0 * 100).rounded() / 100 },
                      role: playerRoles?[i].rawValue, crouched: p.pose.map { $0.crouched },
                      joints: p.pose.map { $0.joints.map { ($0 * 1000).rounded() / 1000 } })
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
            movers: speeds.filter { $0 >= config.runnerSpeed }.count,
            maxPersonSpeed: speeds.max() ?? 0,
            brightnessShift: grid.brightnessShift,
            globalChange: grid.activeFraction > config.globalChangeFraction,
            personBoxes: personBoxes,
            scene: scene
        )
        return features
    }

    // MARK: - Body pose

    /// Gives each person the body pose whose joints fall mostly inside their box.
    private static func attach(_ observations: [VNHumanBodyPoseObservation], to people: inout [PersonObservation], aspect: Double) {
        var taken = Set<Int>()
        for obs in observations {
            guard let pose = bodyPose(obs, aspect: aspect) else { continue }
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

    private static func bodyPose(_ obs: VNHumanBodyPoseObservation, aspect: Double) -> BodyPose? {
        guard let points = try? obs.recognizedPoints(.all) else { return nil }
        typealias J = VNHumanBodyPoseObservation.JointName
        /// Top-left origin, normalised.
        func p(_ j: J) -> CGPoint? {
            guard let r = points[j], r.confidence > 0.3 else { return nil }
            return CGPoint(x: r.location.x, y: 1 - r.location.y)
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
