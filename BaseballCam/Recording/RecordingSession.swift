import AVFoundation
import Foundation

/// One recording of a game: two full-length camera files plus the switch data.
///
/// Folder layout (Documents/Recordings/<timestamp>/, visible in the Files app):
///   wide.mov        full-length wide camera (wide-2.mov, wide-3.mov… if its resolution changed when hot)
///   tele.mov        full-length zoom camera (tele-2.mov…)
///   segments.jsonl  which file covers which part of the timeline (crash-safe)
///   switches.json   final switch list + segments (written on stop)
///   switches.jsonl  switch events as they happen (crash-safe)
///   analysis.jsonl  per-frame vision features, for tuning the director offline
///   radar.jsonl     pitch speeds from the radar gun (if connected)
///   events.jsonl    thermal quality changes etc.
///   session.json    devices, formats, director settings
final class RecordingSession {
    let folder: URL
    let startedAt = Date()

    /// Current writer per camera (replaced when the camera's resolution changes). Guarded by `lock`.
    private var writers: [CameraRole: CameraFileWriter]
    private var videoSegments: [CameraRole: [VideoSegment]] = [:]
    private let format: FormatChoice
    private let audioSettings: [String: Any]?
    /// Writers being finished after a resolution change.
    private let finishing = DispatchGroup()
    private let segmentLog: JSONLWriter

    // State touched from the data queue (video/audio) and the analysis queue (decisions).
    private let lock = NSLock()
    private var t0: CMTime?
    private var lastPTS: CMTime?
    private var initialCamera: CameraRole
    private var switches: [SwitchEvent] = []
    private var stopped = false

    private let switchLog: JSONLWriter
    private let analysisLog: JSONLWriter
    private let radarLog: JSONLWriter
    private let eventLog: JSONLWriter

    static var recordingsRoot: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Recordings", isDirectory: true)
    }

    init(configuration: CaptureConfiguration, initialCamera: CameraRole, directorConfig: DirectorConfig) throws {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        folder = Self.recordingsRoot.appendingPathComponent(formatter.string(from: startedAt), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        format = configuration.format
        audioSettings = configuration.audioRecordingSettings
        self.initialCamera = initialCamera

        var writers: [CameraRole: CameraFileWriter] = [:]
        for role in CameraRole.allCases {
            writers[role] = try CameraFileWriter(
                role: role,
                url: folder.appendingPathComponent("\(role.rawValue).mov"),
                width: format.width, height: format.height, fps: format.fps,
                recommendedVideoSettings: configuration.videoRecordingSettings[role],
                audioSettings: configuration.audioRecordingSettings
            )
        }
        self.writers = writers
        segmentLog = JSONLWriter(url: folder.appendingPathComponent("segments.jsonl"))

        switchLog = JSONLWriter(url: folder.appendingPathComponent("switches.jsonl"))
        analysisLog = JSONLWriter(url: folder.appendingPathComponent("analysis.jsonl"))
        radarLog = JSONLWriter(url: folder.appendingPathComponent("radar.jsonl"))
        eventLog = JSONLWriter(url: folder.appendingPathComponent("events.jsonl"))

        for role in CameraRole.allCases {
            let first = VideoSegment(camera: role, file: "\(role.rawValue).mov", start: 0, end: nil,
                                     width: format.width, height: format.height)
            videoSegments[role] = [first]
            segmentLog.write(first)
        }
        writeSessionInfo(configuration: configuration, directorConfig: directorConfig)
    }

    var fileURLs: [CameraRole: URL] {
        lock.lock(); defer { lock.unlock() }
        return writers.mapValues(\.url)
    }

    var elapsed: Double {
        lock.lock(); defer { lock.unlock() }
        guard let t0, let lastPTS else { return 0 }
        return max(0, (lastPTS - t0).seconds)
    }

    var framesWritten: [CameraRole: Int] {
        lock.lock(); defer { lock.unlock() }
        return writers.mapValues(\.framesWritten)
    }
    var writerError: Error? {
        lock.lock(); defer { lock.unlock() }
        return writers.values.compactMap(\.error).first
    }

    // MARK: - Media (data queue)

    func appendVideo(_ sampleBuffer: CMSampleBuffer, role: CameraRole) {
        let pts = sampleBuffer.presentationTimeStamp
        lock.lock()
        if stopped { lock.unlock(); return }
        if t0 == nil {
            // The first video frame (from either camera) defines t = 0 for BOTH files.
            t0 = pts
            writers.values.forEach { $0.start(at: pts) }
        }
        guard let t0, pts >= t0 else { lock.unlock(); return }
        if lastPTS == nil || pts > lastPTS! { lastPTS = pts }

        // Resolution changed (thermal step-down or recovery): finish this camera's file and start
        // a new one at the real size, instead of scaling frames back to the old size.
        if let image = sampleBuffer.imageBuffer, let current = writers[role] {
            let w = Int32(CVPixelBufferGetWidth(image)), h = Int32(CVPixelBufferGetHeight(image))
            if w != current.width || h != current.height {
                startNewSegment(role: role, width: w, height: h, at: pts, t0: t0, sampleBuffer: sampleBuffer)
            }
        }
        let writer = writers[role]
        lock.unlock()
        writer?.appendVideo(sampleBuffer)
    }

    /// Caller holds `lock`.
    private func startNewSegment(role: CameraRole, width: Int32, height: Int32, at pts: CMTime, t0: CMTime,
                                 sampleBuffer: CMSampleBuffer) {
        let index = (videoSegments[role]?.count ?? 0) + 1
        let name = "\(role.rawValue)-\(index).mov"
        let duration = sampleBuffer.duration
        let fps = duration.isValid && duration.seconds > 0 ? (1 / duration.seconds).rounded() : format.fps
        let writer: CameraFileWriter
        do {
            // nil recommended settings: the writer derives HEVC settings for the new size.
            writer = try CameraFileWriter(role: role, url: folder.appendingPathComponent(name), width: width, height: height,
                                          fps: fps, recommendedVideoSettings: nil, audioSettings: audioSettings)
        } catch {
            print("[\(role)] could not start \(name): \(error)") // keep writing the old file rather than lose footage
            return
        }
        if let old = writers[role] {
            finishing.enter()
            old.finish(at: pts) { self.finishing.leave() }
        }
        writer.start(at: pts) // file-local time 0 = this frame
        writers[role] = writer

        let t = (pts - t0).seconds
        if var list = videoSegments[role], !list.isEmpty {
            list[list.count - 1].end = t
            videoSegments[role] = list
        }
        let segment = VideoSegment(camera: role, file: name, start: t, end: nil, width: width, height: height)
        videoSegments[role, default: []].append(segment)
        segmentLog.write(segment)
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        let started = t0 != nil && !stopped
        let current = Array(writers.values)
        lock.unlock()
        guard started else { return }
        // The same microphone track goes into both cameras' files so either one stands alone.
        current.forEach { $0.appendAudio(sampleBuffer) }
    }

    // MARK: - Director data (analysis queue)

    /// Converts a host-clock time (seconds) to the file timeline. nil until the first frame.
    func fileTime(hostSeconds: Double) -> Double? {
        lock.lock(); defer { lock.unlock() }
        guard let t0 else { return nil }
        return hostSeconds - t0.seconds
    }

    func record(_ decision: DirectorDecision) {
        lock.lock()
        guard let t0, !stopped else {
            // Switch happened before the first frame was written: it just sets the starting shot.
            if self.t0 == nil { initialCamera = decision.camera }
            lock.unlock()
            return
        }
        let base = t0.seconds
        if decision.isVeto {
            // Hindsight: erase the false-alarm switch from the edit. The crash-safe JSONL
            // still gets a "veto" line so readers of it can drop the preceding switch too.
            if let last = switches.last, last.source == "auto", last.camera != decision.camera {
                switches.removeLast()
            }
            let event = SwitchEvent(t: max(0, decision.cutHostTime - base), detectedAt: max(0, decision.hostTime - base),
                                    camera: decision.camera, reason: decision.reason, confidence: 1, source: "veto")
            lock.unlock()
            switchLog.write(event)
            return
        }
        var event = SwitchEvent(
            t: max(0, decision.cutHostTime - base),
            detectedAt: max(0, decision.hostTime - base),
            camera: decision.camera,
            reason: decision.reason,
            confidence: decision.confidence,
            source: decision.isManual ? "manual" : "auto"
        )
        // A back-dated cut must never land before the previous switch.
        if let previous = switches.last, event.t <= previous.t {
            event.t = min(previous.t + 0.05, event.detectedAt)
        }
        switches.append(event)
        lock.unlock()
        switchLog.write(event)
    }

    func recordRadar(speed: Double, unit: SpeedUnit, hostTime: Double, raw: Data) {
        guard let t = fileTime(hostSeconds: hostTime), t >= 0 else { return }
        radarLog.write(RadarReading(t: t, speed: speed, unit: unit, hex: raw.hexString))
    }

    /// Notable events, e.g. thermal quality changes, with each camera's format at that moment.
    func recordEvent(kind: String, message: String, tiers: [CameraRole: FormatTier]) {
        let t = fileTime(hostSeconds: CMClockGetTime(CMClockGetHostTimeClock()).seconds) ?? 0
        eventLog.write(SessionEvent(t: max(0, t), kind: kind, message: message,
                                    wide: tiers[.wide]?.shortLabel, tele: tiers[.tele]?.shortLabel))
    }

    func recordAnalysis(_ features: FrameFeatures, state: String, program: CameraRole) {
        guard let t = fileTime(hostSeconds: features.hostTime) else { return }
        analysisLog.write(AnalysisRecord(t: t, features: features, state: state, program: program))
    }

    // MARK: - Stop

    func stop(completion: @escaping (URL) -> Void) {
        lock.lock()
        stopped = true
        let endTime = lastPTS
        let duration = (t0 != nil && lastPTS != nil) ? (lastPTS! - t0!).seconds : 0
        for role in CameraRole.allCases {
            if var list = videoSegments[role], !list.isEmpty {
                list[list.count - 1].end = duration
                videoSegments[role] = list
            }
        }
        let currentWriters = Array(writers.values)
        var doc = SwitchDocument(
            createdAt: startedAt,
            // The first file per camera (older readers). The full list is in videoSegments.
            files: Dictionary(uniqueKeysWithValues: CameraRole.allCases.map { ($0.rawValue, "\($0.rawValue).mov") }),
            video: .init(width: format.width, height: format.height, fps: format.fps),
            duration: duration,
            initialCamera: initialCamera,
            switches: switches,
            segments: SwitchDocument.segments(initial: initialCamera, switches: switches, duration: duration)
        )
        doc.videoSegments = Dictionary(uniqueKeysWithValues: videoSegments.map { ($0.key.rawValue, $0.value) })
        lock.unlock()

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(doc) {
            try? data.write(to: folder.appendingPathComponent("switches.json"))
        }
        switchLog.close()
        analysisLog.close()
        radarLog.close()
        eventLog.close()
        segmentLog.close()

        let group = DispatchGroup()
        for writer in currentWriters {
            group.enter()
            writer.finish(at: endTime) { group.leave() }
        }
        group.enter()
        finishing.notify(queue: .global()) { group.leave() } // files closed after a resolution change
        group.notify(queue: .main) { completion(self.folder) }
    }

    private func writeSessionInfo(configuration: CaptureConfiguration, directorConfig: DirectorConfig) {
        let info: [String: Any] = [
            "startedAt": ISO8601DateFormatter().string(from: startedAt),
            "format": ["width": format.width, "height": format.height, "fps": format.fps],
            "wideDevice": configuration.pair.wide.localizedName,
            "teleDevice": configuration.pair.tele.localizedName,
            "opticalZoomRatio": configuration.opticalZoomRatio,
            "hardwareCost": configuration.hardwareCost,
            "systemPressureCost": configuration.systemPressureCost,
            "director": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(directorConfig))) ?? [:],
        ]
        if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: folder.appendingPathComponent("session.json"))
        }
    }
}

private struct SessionEvent: Encodable {
    let t: Double
    let kind: String
    let message: String
    let wide: String?
    let tele: String?
}

private struct AnalysisRecord: Encodable {
    let t: Double
    let features: FrameFeatures
    let state: String
    let program: CameraRole
}
