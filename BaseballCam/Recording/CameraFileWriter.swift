import AVFoundation
import CoreImage
import VideoToolbox

/// Writes one camera's full-length video (+ the shared microphone audio) to a .mov file.
///
/// Both writers start their session at the *same* source time (`t0`), so time `t`
/// in wide.mov and tele.mov is the same instant. Not thread-safe: use from the
/// capture data queue only.
final class CameraFileWriter {
    let role: CameraRole
    let url: URL
    /// The file's frame size. Frames of another size need a new file (see RecordingSession).
    let width: Int32
    let height: Int32

    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput?
    private var sessionStarted = false
    private lazy var stamper = BadgeStamper()

    private(set) var framesWritten = 0
    private(set) var framesSkipped = 0
    var error: Error? { writer.error }
    var isFailed: Bool { writer.status == .failed }

    init(role: CameraRole, url: URL, width: Int32, height: Int32, fps: Double,
         recommendedVideoSettings: [String: Any]?, audioSettings: [String: Any]?) throws {
        self.role = role
        self.url = url
        self.width = width
        self.height = height
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // Fragmented writing: if the app crashes or the phone dies in the 7th inning,
        // everything up to the last fragment is still playable.
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)

        var settings = recommendedVideoSettings ?? [:]
        if settings.isEmpty {
            // ~0.12 bits per pixel with HEVC: 4K30 ≈ 30 Mbps, 1080p60 ≈ 15 Mbps.
            let bitrate = Int(Double(width) * Double(height) * fps * 0.12)
            settings = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: bitrate,
                    AVVideoExpectedSourceFrameRateKey: fps,
                    AVVideoMaxKeyFrameIntervalDurationKey: 2,
                    AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel as String,
                ] as [String: Any],
            ]
        }
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else {
            throw NSError(domain: "BaseballCam", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot add video input for \(role)"])
        }
        writer.add(videoInput)

        if let audioSettings {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            } else {
                audioInput = nil
            }
        } else {
            audioInput = nil
        }
    }

    /// Starts writing with time zero at `t0` (host clock).
    func start(at t0: CMTime) {
        guard !sessionStarted else { return }
        guard writer.startWriting() else {
            print("[\(role)] startWriting failed: \(String(describing: writer.error))")
            return
        }
        writer.startSession(atSourceTime: t0)
        sessionStarted = true
    }

    /// `overlay`: the graphic to draw into this frame (on a copy: the camera's buffer is shared
    /// with the preview, the director and the stream). If the copy fails, the frame is written as is.
    func appendVideo(_ sampleBuffer: CMSampleBuffer, overlay: CIImage? = nil) {
        guard sessionStarted, writer.status == .writing else { return }
        guard videoInput.isReadyForMoreMediaData else {
            framesSkipped += 1
            return
        }
        let frame = overlay.flatMap { stamper.stamp(sampleBuffer, image: $0) } ?? sampleBuffer
        if videoInput.append(frame) {
            framesWritten += 1
        } else {
            framesSkipped += 1
        }
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        guard sessionStarted, writer.status == .writing, let audioInput else { return }
        if audioInput.isReadyForMoreMediaData {
            audioInput.append(sampleBuffer)
        }
    }

    func finish(at endTime: CMTime?, completion: @escaping () -> Void) {
        guard sessionStarted, writer.status == .writing else {
            completion()
            return
        }
        if let endTime { writer.endSession(atSourceTime: endTime) }
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        writer.finishWriting {
            if let error = self.writer.error { print("[\(self.role)] finish error: \(error)") }
            completion()
        }
    }
}
