import AVFoundation
import Vision

/// Features extracted from one analysed frame. Logged to analysis.jsonl so the
/// thresholds can be tuned offline against the recorded video.
struct FrameFeatures: Codable {
    /// Host-clock time of the frame (seconds).
    var hostTime: Double
    /// Mean absolute luma change vs. the previous analysed wide frame (0...1), inside the ROI.
    var wideMotion: Double
    /// Fraction of grid cells in the ROI that changed noticeably (0...1).
    var wideActiveFraction: Double
    /// Same as wideMotion, for the tele camera (batter/pitcher close-up).
    var teleMotion: Double
    /// People detected in the wide frame.
    var people: Int
    /// People moving faster than `DirectorConfig.moverSpeed`.
    var movers: Int
    /// Fastest tracked person speed (frame-widths per second).
    var maxPersonSpeed: Double
}

/// Cheap frame-differencing motion detector on a downsampled luma grid.
final class MotionGrid {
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

    /// Returns (meanDiff 0...1, activeFraction 0...1).
    func update(with pixelBuffer: CVPixelBuffer, cellThreshold: Int = 14) -> (Double, Double) {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(pixelBuffer) > 0,
              let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return (0, 0) }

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
        guard let previous else { return (0, 0) }

        let firstRow = Int(Double(rows) * ignoreTopFraction)
        var sum = 0
        var active = 0
        var count = 0
        for r in firstRow..<rows {
            for c in 0..<columns {
                let i = r * columns + c
                let diff = abs(Int(current[i]) - Int(previous[i]))
                sum += diff
                if diff > cellThreshold { active += 1 }
                count += 1
            }
        }
        guard count > 0 else { return (0, 0) }
        return (Double(sum) / Double(count) / 255.0, Double(active) / Double(count))
    }
}

/// Very small nearest-neighbour tracker for person bounding boxes.
final class PersonTracker {
    private var lastCenters: [CGPoint] = []
    private var lastTime: Double?

    /// Returns speeds (frame-widths per second) for each current box that could be matched.
    func update(boxes: [CGRect], time: Double, aspect: Double) -> [Double] {
        defer {
            lastCenters = boxes.map { CGPoint(x: $0.midX, y: $0.midY) }
            lastTime = time
        }
        guard let lastTime, time > lastTime, !lastCenters.isEmpty else { return [] }
        let dt = time - lastTime
        var speeds: [Double] = []
        for box in boxes {
            let c = CGPoint(x: box.midX, y: box.midY)
            // Vision coordinates are normalised per axis; scale y into width units.
            let best = lastCenters.map { p -> Double in
                let dx = Double(c.x - p.x)
                let dy = Double(c.y - p.y) / aspect
                return (dx * dx + dy * dy).squareRoot()
            }.min() ?? .infinity
            // Ignore implausible jumps (a different person matched).
            let maxJump = max(box.width, box.height) * 1.5
            if best <= Double(maxJump) { speeds.append(best / dt) }
        }
        return speeds
    }

    func reset() { lastCenters = []; lastTime = nil }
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

    private let lock = NSLock()
    private var busy = false
    private var lastWideAnalysis: Double = 0
    private var lastTeleAnalysis: Double = 0
    private var latestTeleMotion: Double = 0

    var config: DirectorConfig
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
        }
    }

    // MARK: - Synchronous API (also used by the DirectorLab Mac tool to replay video files)

    /// Updates the tele motion value that the next wide analysis reports.
    func updateTeleMotion(_ pixelBuffer: CVPixelBuffer) {
        let (motion, _) = teleGrid.update(with: pixelBuffer)
        lock.lock(); latestTeleMotion = motion; lock.unlock()
    }

    /// Analyses one wide frame (NV12 / 420f pixel buffer, upright) and returns its features.
    func analyzeWideFrame(_ pixelBuffer: CVPixelBuffer, time: Double) -> FrameFeatures {
        wideGrid.ignoreTopFraction = config.ignoreTopFraction
        let (motion, active) = wideGrid.update(with: pixelBuffer)

        var boxes: [CGRect] = []
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        do {
            try handler.perform([humanRequest])
            boxes = (humanRequest.results ?? [])
                .filter { $0.confidence > 0.3 }
                .map(\.boundingBox)
                // Ignore detections in the top band (stands) — Vision y is bottom-up.
                .filter { $0.midY < 1 - config.ignoreTopFraction }
        } catch {
            // Vision failure just means "no people" for this frame.
        }

        let w = Double(CVPixelBufferGetWidth(pixelBuffer))
        let h = Double(CVPixelBufferGetHeight(pixelBuffer))
        let speeds = tracker.update(boxes: boxes, time: time, aspect: w / max(h, 1))

        lock.lock()
        let teleMotion = latestTeleMotion
        lock.unlock()

        let features = FrameFeatures(
            hostTime: time,
            wideMotion: motion,
            wideActiveFraction: active,
            teleMotion: teleMotion,
            people: boxes.count,
            movers: speeds.filter { $0 >= config.moverSpeed }.count,
            maxPersonSpeed: speeds.max() ?? 0
        )
        return features
    }
}
