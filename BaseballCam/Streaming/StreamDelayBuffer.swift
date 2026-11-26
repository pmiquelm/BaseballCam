import AVFoundation
import CoreImage
import CoreMedia
import VideoToolbox

/// Delays the live stream by a few seconds so camera switches can use hindsight.
///
/// Frames from BOTH cameras are scaled to the stream size and held for `delay` seconds.
/// Which camera is sent is only decided when a frame leaves the buffer, by looking it up in
/// the cut timeline. Since the director back-dates its cuts to the start of the action
/// (and can veto false alarms), the stream cuts exactly where the recorded edit does,
/// instead of a few hundred ms late.
///
/// Memory: delay × fps × 2 cameras frames at stream size. 3 s at 1080p30 ≈ 180 frames ≈ 560 MB.
/// Frames are copied into our own pool, so the camera's capture buffers are never held.
///
/// `pushVideo` / `pushAudio` must be called from one serial queue (the capture data queue).
/// `addCut` may be called from any queue.
final class StreamDelayBuffer {
    let delay: Double
    let width: Int
    let height: Int
    let maxBufferedFrames: Int

    /// Called on the capture data queue with delayed, already-switched program frames.
    var onVideo: ((CMSampleBuffer) -> Void)?
    var onAudio: ((AVAudioPCMBuffer, AVAudioTime) -> Void)?

    private(set) var droppedFrames = 0

    // Data-queue state.
    private var frames: [CameraRole: [CMSampleBuffer]] = [.wide: [], .tele: []]
    private var audio: [(buffer: AVAudioPCMBuffer, when: AVAudioTime, pts: Double)] = []
    private var transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var formatDescription: CMVideoFormatDescription?

    // Timeline state (shared with the analysis queue).
    private struct Cut { let t: Double; let camera: CameraRole }
    private let timelineLock = NSLock()
    private var baseCamera: CameraRole
    private var cuts: [Cut] = []
    private var _onAirCamera: CameraRole

    // Speed badges (pitch speed graphic), shared with the main queue.
    private struct Badge { let from: Double; let until: Double; let image: CIImage }
    private var badges: [Badge] = []
    private lazy var ciContext = CIContext(options: [.cacheIntermediates: false])

    /// Shows `text` (e.g. "72 mph") on the stream from host time `t` for `duration` seconds.
    /// Because the stream is delayed, the badge appears right after the pitch on the viewers' screen.
    func addBadge(_ text: String, at t: Double, duration: Double) {
        guard let image = SpeedBadge.image(text: text, frameHeight: height) else { return }
        timelineLock.lock()
        badges.removeAll { $0.until < t }
        // A new pitch replaces the previous badge.
        badges = badges.map { Badge(from: $0.from, until: min($0.until, t), image: $0.image) }
        badges.append(Badge(from: t, until: t + duration, image: image))
        timelineLock.unlock()
    }

    /// The camera viewers are currently seeing (lags the director by `delay`).
    var onAirCamera: CameraRole {
        timelineLock.lock(); defer { timelineLock.unlock() }
        return _onAirCamera
    }

    static func estimatedMemoryMB(delay: Double, fps: Double, width: Int, height: Int) -> Double {
        let frames = Double(bufferCount(delay: delay, fps: fps))
        return frames * Double(width * height) * 1.5 / 1_000_000
    }

    private static func bufferCount(delay: Double, fps: Double) -> Int {
        Int(((delay + 0.5) * fps * 2).rounded(.up)) + 8
    }

    init(delay: Double, width: Int, height: Int, fps: Double, initialCamera: CameraRole) {
        self.delay = delay
        self.width = width
        self.height = height
        self.maxBufferedFrames = Self.bufferCount(delay: delay, fps: fps)
        self.baseCamera = initialCamera
        self._onAirCamera = initialCamera
        setUpScaler()
    }

    // MARK: - Timeline

    /// Registers a switch to `camera` starting at host time `t`. A cut earlier than
    /// existing ones replaces them (hindsight wins), which is also how vetoes work:
    /// cutting back to the resting camera at the vetoed cut's time erases that cut.
    func addCut(at t: Double, camera: CameraRole) {
        timelineLock.lock()
        cuts.removeAll { $0.t >= t }
        let previous = cuts.last?.camera ?? baseCamera
        if previous != camera { cuts.append(Cut(t: t, camera: camera)) }
        timelineLock.unlock()
    }

    private func camera(at t: Double) -> CameraRole {
        // Caller holds timelineLock.
        var cam = baseCamera
        for cut in cuts {
            if cut.t <= t { cam = cut.camera } else { break }
        }
        return cam
    }

    private func pruneTimeline(before cutoff: Double) {
        // Caller holds timelineLock. Fold cuts already in the past into baseCamera.
        while let first = cuts.first, first.t <= cutoff {
            baseCamera = first.camera
            cuts.removeFirst()
        }
    }

    // MARK: - Input (data queue)

    func pushVideo(_ sampleBuffer: CMSampleBuffer, role: CameraRole) {
        let pts = sampleBuffer.presentationTimeStamp.seconds
        if let copy = scaledCopy(of: sampleBuffer) {
            frames[role, default: []].append(copy)
        } else {
            droppedFrames += 1
        }
        drain(now: pts)
    }

    func pushAudio(_ sampleBuffer: CMSampleBuffer) {
        guard let converted = AudioBufferConverter.pcmBuffer(from: sampleBuffer) else { return }
        audio.append((converted.buffer, converted.when, sampleBuffer.presentationTimeStamp.seconds))
    }

    // MARK: - Output

    private func drain(now: Double) {
        let cutoff = now - delay

        var released: [(pts: Double, role: CameraRole, sb: CMSampleBuffer)] = []
        for role in CameraRole.allCases {
            var queue = frames[role] ?? []
            var n = 0
            while n < queue.count, queue[n].presentationTimeStamp.seconds <= cutoff {
                released.append((queue[n].presentationTimeStamp.seconds, role, queue[n]))
                n += 1
            }
            if n > 0 {
                queue.removeFirst(n)
                frames[role] = queue
            }
        }
        released.sort { $0.pts < $1.pts }

        timelineLock.lock()
        let picks = released.map { camera(at: $0.pts) }
        let activeBadges = badges
        badges.removeAll { $0.until < cutoff - 1 }
        if let last = released.last { _onAirCamera = camera(at: last.pts) }
        pruneTimeline(before: cutoff)
        timelineLock.unlock()

        for (frame, pick) in zip(released, picks) where frame.role == pick {
            if let badge = activeBadges.last(where: { frame.pts >= $0.from && frame.pts < $0.until }),
               let pixelBuffer = frame.sb.imageBuffer {
                drawBadge(badge.image, into: pixelBuffer)
            }
            onVideo?(frame.sb)
        }

        var a = 0
        while a < audio.count, audio[a].pts <= cutoff {
            onAudio?(audio[a].buffer, audio[a].when)
            a += 1
        }
        if a > 0 { audio.removeFirst(a) }
    }

    /// Draws the (opaque) badge into the bottom-left corner of our own copy of the frame.
    private func drawBadge(_ badge: CIImage, into pixelBuffer: CVPixelBuffer) {
        let margin = CGFloat(height) * 0.04
        let rect = CGRect(x: margin, y: margin, width: badge.extent.width, height: badge.extent.height)
        // Draw only the badge's own rectangle; the rest of the frame is left untouched.
        let destination = CIRenderDestination(pixelBuffer: pixelBuffer)
        _ = try? ciContext.startTask(toRender: badge, from: badge.extent, to: destination, at: rect.origin)
            .waitUntilCompleted()
    }

    // MARK: - Scaling

    private func setUpScaler() {
        var session: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &session)
        transfer = session

        let pixelAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        let poolAttributes: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 8,
        ]
        var newPool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes as CFDictionary, pixelAttributes as CFDictionary, &newPool)
        pool = newPool
    }

    private func scaledCopy(of sampleBuffer: CMSampleBuffer) -> CMSampleBuffer? {
        guard let source = sampleBuffer.imageBuffer, let pool, let transfer else { return nil }

        // The allocation threshold caps memory: if the buffer is full we drop instead of growing.
        var output: CVPixelBuffer?
        let aux = [kCVPixelBufferPoolAllocationThresholdKey as String: maxBufferedFrames] as CFDictionary
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool, aux, &output)
        guard status == kCVReturnSuccess, let output else { return nil }

        guard VTPixelTransferSessionTransferImage(transfer, from: source, to: output) == noErr else { return nil }

        if formatDescription == nil || !CMVideoFormatDescriptionMatchesImageBuffer(formatDescription!, imageBuffer: output) {
            var fd: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: output, formatDescriptionOut: &fd)
            formatDescription = fd
        }
        guard let formatDescription else { return nil }

        var timing = CMSampleTimingInfo(
            duration: sampleBuffer.duration,
            presentationTimeStamp: sampleBuffer.presentationTimeStamp,
            decodeTimeStamp: .invalid
        )
        var copy: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: output,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &copy
        )
        return copy
    }
}
