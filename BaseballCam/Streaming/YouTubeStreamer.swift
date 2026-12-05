import AVFoundation
import HaishinKit
import RTMPHaishinKit
import VideoToolbox

struct StreamSettings: Codable, Equatable {
    /// YouTube Studio > Go Live > Stream > "Stream URL".
    var serverURL: String = "rtmp://a.rtmp.youtube.com/live2"
    /// YouTube Studio > Go Live > Stream > "Stream key".
    var streamKey: String = ""
    var width: Int = 1920
    var height: Int = 1080
    /// YouTube recommends 4.5–9 Mbps for 1080p30, 6–12 Mbps for 1080p60.
    var videoBitrateKbps: Int = 6000
    var audioBitrateKbps: Int = 128
    /// Automatically reconnect if the connection drops.
    var autoReconnect: Bool = true
    /// Live stream delay. Lets the director use hindsight: cuts land on the start of the
    /// action and false alarms are vetoed before viewers see them. It also lets a live score change be
    /// dated back to the scorer's tap: 5 s covers a slow trip through the sheet script (about 930 MB of
    /// frames at 1080p30). 0 = no delay.
    var delaySeconds: Double = 5
}

/// Publishes the *program* feed (whichever camera the director picked) to YouTube over RTMP,
/// using HaishinKit. We feed raw camera frames into HaishinKit's encoder ourselves, because
/// HaishinKit's own capture mixer can't share our AVCaptureMultiCamSession.
///
/// Recording to disk is completely independent: if the stream drops, the recording continues.
final class YouTubeStreamer {
    enum State: Equatable {
        case idle
        case connecting
        case live
        case reconnecting
        case failed(String)

        var label: String {
            switch self {
            case .idle: return "Off"
            case .connecting: return "Connecting…"
            case .live: return "LIVE"
            case .reconnecting: return "Reconnecting…"
            case .failed(let m): return "Error: \(m)"
            }
        }
    }

    private enum Item {
        case video(CMSampleBuffer)
        case audio(AVAudioPCMBuffer, AVAudioTime)
    }

    var onStateChange: ((State) -> Void)?
    /// The first video frame of each connection, with its presentation time (host clock: when it
    /// was filmed). The stream delay holds frames back but keeps their times. Called on the capture
    /// data queue.
    var onFirstFrame: ((CMTime) -> Void)?

    private let lock = NSLock()
    private var _state: State = .idle
    private var acceptingMedia = false
    private var wantsLive = false
    private var lastVideoPTS: CMTime = .negativeInfinity

    private var connection: RTMPConnection?
    private var stream: RTMPStream?
    private var continuation: AsyncStream<Item>.Continuation?
    private var runTask: Task<Void, Never>?

    var state: State {
        lock.lock(); defer { lock.unlock() }
        return _state
    }

    // MARK: - Control

    func start(settings: StreamSettings, fps: Double) {
        lock.lock()
        guard !wantsLive else { lock.unlock(); return }
        wantsLive = true
        lock.unlock()

        runTask = Task { [weak self] in
            await self?.runLoop(settings: settings, fps: fps)
        }
    }

    func stop() {
        lock.lock()
        wantsLive = false
        acceptingMedia = false
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.finish()
        runTask?.cancel()
        let connection = self.connection
        let stream = self.stream
        Task {
            _ = try? await stream?.close()
            try? await connection?.close()
        }
        setState(.idle)
    }

    // MARK: - Media input (called from the capture data queue)

    /// Video frame from the current program camera.
    func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        let pts = sampleBuffer.presentationTimeStamp
        lock.lock()
        // When switching cameras the first frame from the new camera can be a few ms
        // older than the last frame we sent; the encoder requires increasing timestamps.
        guard acceptingMedia, pts > lastVideoPTS else { lock.unlock(); return }
        let first = lastVideoPTS.isNegativeInfinity
        lastVideoPTS = pts
        let continuation = self.continuation
        lock.unlock()
        continuation?.yield(.video(sampleBuffer))
        if first { onFirstFrame?(pts) }
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        let continuation = acceptingMedia ? self.continuation : nil
        lock.unlock()
        guard let continuation, let converted = AudioBufferConverter.pcmBuffer(from: sampleBuffer) else { return }
        continuation.yield(.audio(converted.buffer, converted.when))
    }

    /// Already-converted audio (used by StreamDelayBuffer).
    func appendAudio(_ buffer: AVAudioPCMBuffer, when: AVAudioTime) {
        lock.lock()
        let continuation = acceptingMedia ? self.continuation : nil
        lock.unlock()
        continuation?.yield(.audio(buffer, when))
    }

    // MARK: - Private

    private func runLoop(settings: StreamSettings, fps: Double) async {
        var attempt = 0
        while !Task.isCancelled && isWanted {
            setState(attempt == 0 ? .connecting : .reconnecting)
            do {
                try await connectAndPump(settings: settings, fps: fps)
                // Pump ended: either stop() was called or the connection closed.
            } catch {
                StreamLog.shared.write("connection-error", Self.describe(error), ["attempt": attempt])
                if !settings.autoReconnect || !isWanted {
                    setState(.failed(Self.describe(error)))
                    lock.lock(); wantsLive = false; lock.unlock()
                    return
                }
            }
            guard settings.autoReconnect, isWanted else { break }
            attempt += 1
            try? await Task.sleep(nanoseconds: UInt64(min(10, 2 * attempt)) * 1_000_000_000)
        }
    }

    private var isWanted: Bool {
        lock.lock(); defer { lock.unlock() }
        return wantsLive
    }

    private func connectAndPump(settings: StreamSettings, fps: Double) async throws {
        let connection = RTMPConnection()
        let stream = RTMPStream(connection: connection)
        self.connection = connection
        self.stream = stream

        var video = VideoCodecSettings(
            videoSize: CGSize(width: settings.width, height: settings.height),
            bitRate: settings.videoBitrateKbps * 1000,
            profileLevel: kVTProfileLevel_H264_High_AutoLevel as String,
            scalingMode: .trim,
            maxKeyFrameIntervalDuration: 2, // YouTube wants a keyframe at least every 2-4s
            expectedFrameRate: fps
        )
        video.isLowLatencyRateControlEnabled = false
        try await stream.setVideoSettings(video)
        try await stream.setAudioSettings(AudioCodecSettings(bitRate: settings.audioBitrateKbps * 1000))

        let base = settings.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = settings.streamKey.trimmingCharacters(in: .whitespacesAndNewlines)
        StreamLog.shared.write("connecting", "to \(URL(string: base)?.host ?? base)", ["key": StreamLog.keyHint(key)])
        _ = try await connection.connect(base)
        _ = try await stream.publish(key)
        StreamLog.shared.write("published", "the server took the stream key")

        let (items, continuation) = AsyncStream<Item>.makeStream(bufferingPolicy: .bufferingNewest(90))
        lock.lock(); self.continuation = continuation; lock.unlock()

        // Watch for the connection closing underneath us.
        let statusTask = Task { [weak self] in
            for await status in await connection.status {
                if status.code == RTMPConnection.Code.connectClosed.rawValue ||
                    status.code == RTMPConnection.Code.connectFailed.rawValue {
                    self?.lock.lock(); self?.acceptingMedia = false; self?.lock.unlock()
                    StreamLog.shared.write("connection-closed", status.code)
                    continuation.finish()
                    break
                }
            }
        }

        lock.lock()
        acceptingMedia = true
        lastVideoPTS = .negativeInfinity
        lock.unlock()
        setState(.live)

        // Single consumer keeps frames in order.
        for await item in items {
            switch item {
            case .video(let sb):
                await stream.append(sb)
            case .audio(let buffer, let when):
                await stream.append(buffer, when: when)
            }
        }

        statusTask.cancel()
        lock.lock(); acceptingMedia = false; lock.unlock()
        _ = try? await stream.close()
        try? await connection.close()
    }

    private func setState(_ s: State) {
        lock.lock()
        let changed = _state != s
        _state = s
        lock.unlock()
        if changed {
            DispatchQueue.main.async { self.onStateChange?(s) }
        }
    }

    private static func describe(_ error: Error) -> String {
        if case RTMPConnection.Error.requestFailed(let response) = error {
            return "connection rejected (\(response.status?.code ?? "unknown"))"
        }
        if case RTMPStream.Error.requestFailed(let response) = error {
            return "publish rejected (\(response.status?.code ?? "unknown")) — check the stream key"
        }
        return error.localizedDescription
    }
}

/// Converts capture audio (CMSampleBuffer, LPCM) into the AVAudioPCMBuffer + AVAudioTime
/// form HaishinKit's AAC encoder takes, keeping timestamps on the same host clock as video.
enum AudioBufferConverter {
    static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> (buffer: AVAudioPCMBuffer, when: AVAudioTime)? {
        guard let description = sampleBuffer.formatDescription else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList
        )
        guard status == noErr else { return nil }
        let pts = sampleBuffer.presentationTimeStamp
        let when = AVAudioTime(
            hostTime: CMClockConvertHostTimeToSystemUnits(pts),
            sampleTime: AVAudioFramePosition(pts.seconds * format.sampleRate),
            atRate: format.sampleRate
        )
        return (buffer, when)
    }
}
