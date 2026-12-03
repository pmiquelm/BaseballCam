import AVFoundation
import CoreImage
import Foundation

/// One recording of a game: two full-length camera files plus the switch data.
///
/// Folder layout (Documents/Recordings/<timestamp>/ on the iPhone, visible in the Files app, or
/// <chosen drive folder>/BaseballCam Recordings/<timestamp>/ on an external drive):
///   wide.mov        full-length wide camera (wide-2.mov, wide-3.mov… if its resolution changed when hot)
///   tele.mov        full-length zoom camera (tele-2.mov…)
///   segments.jsonl  which file covers which part of the timeline (crash-safe)
///   switches.json   final switch list + segments (written on stop)
///   switches.jsonl  switch events as they happen (crash-safe)
///   analysis.jsonl  per-frame vision features, for tuning the director offline
///   radar.jsonl     pitch speeds from the radar gun (if connected)
///   events.jsonl    thermal quality changes etc.
///   session.json    devices, formats, director settings
///
/// If the external drive is unplugged mid-game, recording continues on the iPhone in
/// Documents/Recordings/<timestamp>-continued/: new video files (numbered on from the drive's),
/// logs named *-continued.jsonl, and the final switches.json. Moving that folder's files into the
/// drive folder (Recordings › Move to drive) puts the whole game back in one place.
final class RecordingSession {
    static let continuedSuffix = "-continued"

    /// The folder the recording started in.
    let primaryFolder: URL
    let startedOnDrive: Bool
    let startedAt = Date()
    /// Called (on main) when the drive disappeared and recording moved to the iPhone.
    var onFailover: (() -> Void)?

    /// Where files are being written now (changes on failover). Guarded by `lock`.
    private var currentFolder: URL
    private let fallbackRoot: URL
    private var failedOver = false
    private var failoverRequested = false
    /// Writers on the unplugged drive: never finished (their files keep everything up to the last
    /// 10-second fragment), only kept alive so they aren't torn down mid-write.
    private var abandoned: [CameraFileWriter] = []
    private var sessionInfo: Data?

    /// Current writer per camera (replaced when the camera's resolution changes). Guarded by `lock`.
    private var writers: [CameraRole: CameraFileWriter]
    private var videoSegments: [CameraRole: [VideoSegment]] = [:]
    private let format: FormatChoice
    /// The cameras being recorded (one in a single-camera setup).
    private let roles: [CameraRole]
    private let audioSettings: [String: Any]?
    /// Writers being finished after a resolution change.
    private let finishing = DispatchGroup()
    private var segmentLog: JSONLWriter

    // State touched from the data queue (video/audio) and the analysis queue (decisions).
    private let lock = NSLock()
    private var t0: CMTime?
    private var lastPTS: CMTime?
    private var initialCamera: CameraRole
    private var switches: [SwitchEvent] = []
    private var stopped = false
    /// The graphic (pitch speed and/or live score) to draw into a frame at host time `t` that is
    /// `height` pixels tall, or nil. Set before the first frame; called on the data queue.
    var overlayImage: ((_ t: Double, _ height: Int) -> CIImage?)?

    private var switchLog: JSONLWriter
    private var analysisLog: JSONLWriter
    private var radarLog: JSONLWriter
    private var eventLog: JSONLWriter

    static var recordingsRoot: URL { StorageLocation.internalRoot }

    /// The folder files are being written to right now.
    var folder: URL {
        lock.lock(); defer { lock.unlock() }
        return currentFolder
    }

    /// True while writing to the external drive (false after a failover to the iPhone).
    var isWritingToDrive: Bool {
        lock.lock(); defer { lock.unlock() }
        return startedOnDrive && !failedOver
    }

    init(configuration: CaptureConfiguration, initialCamera: CameraRole, directorConfig: DirectorConfig,
         root: URL = StorageLocation.internalRoot, onDrive: Bool = false,
         fallbackRoot: URL = StorageLocation.internalRoot) throws {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let folder = root.appendingPathComponent(formatter.string(from: startedAt), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        primaryFolder = folder
        currentFolder = folder
        startedOnDrive = onDrive
        self.fallbackRoot = fallbackRoot

        format = configuration.format
        roles = configuration.roles
        audioSettings = configuration.audioRecordingSettings
        self.initialCamera = initialCamera

        var writers: [CameraRole: CameraFileWriter] = [:]
        for role in configuration.roles {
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

        for role in roles {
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

        // The drive was unplugged (noticed by the app, or a write failed): continue on the iPhone.
        if startedOnDrive && !failedOver && (failoverRequested || writers.values.contains { $0.isFailed }) {
            performFailover(at: pts, t0: t0)
        }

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
        let overlay = sampleBuffer.imageBuffer.flatMap { overlayImage?(pts.seconds, CVPixelBufferGetHeight($0)) }
        writer?.appendVideo(sampleBuffer, overlay: overlay)
    }

    /// Caller holds `lock`.
    private func startNewSegment(role: CameraRole, width: Int32, height: Int32, at pts: CMTime, t0: CMTime,
                                 sampleBuffer: CMSampleBuffer?, finishOld: Bool = true) {
        let index = (videoSegments[role]?.count ?? 0) + 1
        let name = "\(role.rawValue)-\(index).mov"
        let duration = sampleBuffer?.duration ?? .invalid
        let fps = duration.isValid && duration.seconds > 0 ? (1 / duration.seconds).rounded() : format.fps
        let writer: CameraFileWriter
        do {
            // nil recommended settings: the writer derives HEVC settings for the new size.
            writer = try CameraFileWriter(role: role, url: currentFolder.appendingPathComponent(name), width: width, height: height,
                                          fps: fps, recommendedVideoSettings: nil, audioSettings: audioSettings)
        } catch {
            print("[\(role)] could not start \(name): \(error)") // keep writing the old file rather than lose footage
            return
        }
        if let old = writers[role] {
            if finishOld {
                finishing.enter()
                old.finish(at: pts) { self.finishing.leave() }
            } else {
                abandoned.append(old)
            }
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

    /// Ask to move to the iPhone (the app noticed the drive folder disappeared). Happens on the next frame.
    func requestFailover() {
        lock.lock(); failoverRequested = true; lock.unlock()
    }

    /// Caller holds `lock`.
    private func performFailover(at pts: CMTime, t0: CMTime) {
        failedOver = true
        failoverRequested = false
        let continued = fallbackRoot.appendingPathComponent(primaryFolder.lastPathComponent + Self.continuedSuffix,
                                                            isDirectory: true)
        try? FileManager.default.createDirectory(at: continued, withIntermediateDirectories: true)
        currentFolder = continued

        // Fresh logs on the iPhone, named so they don't clash with the drive's when the folders are merged.
        func log(_ base: String) -> JSONLWriter {
            JSONLWriter(url: continued.appendingPathComponent("\(base)\(Self.continuedSuffix).jsonl"))
        }
        switchLog = log("switches")
        analysisLog = log("analysis")
        radarLog = log("radar")
        eventLog = log("events")
        segmentLog = log("segments")
        // The iPhone folder should stand alone too: repeat what happened so far.
        switches.forEach { switchLog.write($0) }
        if let sessionInfo { try? sessionInfo.write(to: continued.appendingPathComponent("session.json")) }

        // New files for both cameras, same size as their current ones.
        for role in roles {
            let last = videoSegments[role]?.last
            startNewSegment(role: role, width: last?.width ?? format.width, height: last?.height ?? format.height,
                            at: pts, t0: t0, sampleBuffer: nil, finishOld: false)
        }
        eventLog.write(SessionEvent(t: (pts - t0).seconds, kind: "storage",
                                    message: "External drive disconnected: recording continued on the iPhone",
                                    wide: nil, tele: nil))
        let callback = onFailover
        DispatchQueue.main.async { callback?() }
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
            let log = switchLog
            lock.unlock()
            log.write(event)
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
        let log = switchLog
        lock.unlock()
        log.write(event)
    }

    /// Logs a pitch speed. `burnedIn`: whether it's drawn into the files (by `overlayImage`).
    func recordRadar(speed: Double, unit: SpeedUnit, hostTime: Double, raw: Data, burnedIn: Bool,
                     verdict: PitchTiming.RadarVerdict) {
        guard let t = fileTime(hostSeconds: hostTime), t >= 0 else { return }
        let shown = verdict.showAt.flatMap { fileTime(hostSeconds: $0) }.map { ($0 * 1000).rounded() / 1000 }
        currentLogs().radar.write(RadarReading(t: t, speed: speed, unit: unit, hex: raw.hexString,
                                               burnedIn: burnedIn ? true : nil, role: verdict.role,
                                               shownAt: shown, note: verdict.note))
    }

    /// Logs a live score change from PitchTracker (nil: taken down) in events.jsonl, at the time it
    /// was shown from, with how long it took from the scorer's tap to this phone.
    func recordLive(_ state: ScoreBugState?, at hostTime: Double, delay: Double?, timing: PitchTiming.LiveTiming) {
        guard let t = fileTime(hostSeconds: hostTime) else { return }
        let pitch = timing.pitchAt.flatMap { fileTime(hostSeconds: $0) }.map { ($0 * 1000).rounded() / 1000 }
        currentLogs().event.write(SessionEvent(t: max(0, t), kind: "live",
                                               message: state?.summary ?? "Live score taken down",
                                               wide: nil, tele: nil, live: state,
                                               tapToCamera: delay.map { ($0 * 10).rounded() / 10 },
                                               timedFrom: timing.anchor.rawValue, pitchT: pitch))
    }

    /// Notable events, e.g. thermal quality changes, with each camera's format at that moment.
    func recordEvent(kind: String, message: String, tiers: [CameraRole: FormatTier]) {
        let t = fileTime(hostSeconds: CMClockGetTime(CMClockGetHostTimeClock()).seconds) ?? 0
        currentLogs().event.write(SessionEvent(t: max(0, t), kind: kind, message: message,
                                    wide: tiers[.wide]?.shortLabel, tele: tiers[.tele]?.shortLabel))
    }

    func recordAnalysis(_ features: FrameFeatures, state: String, program: CameraRole, why: DirectorTrace?) {
        guard let t = fileTime(hostSeconds: features.hostTime) else { return }
        currentLogs().analysis.write(AnalysisRecord(t: t, features: features, state: state, program: program, why: why))
    }

    private func currentLogs() -> (analysis: JSONLWriter, radar: JSONLWriter, event: JSONLWriter) {
        lock.lock(); defer { lock.unlock() }
        return (analysisLog, radarLog, eventLog)
    }

    // MARK: - Stop

    func stop(completion: @escaping (URL) -> Void) {
        lock.lock()
        stopped = true
        let endTime = lastPTS
        let duration = (t0 != nil && lastPTS != nil) ? (lastPTS! - t0!).seconds : 0
        for role in roles {
            if var list = videoSegments[role], !list.isEmpty {
                list[list.count - 1].end = duration
                videoSegments[role] = list
            }
        }
        let currentWriters = Array(writers.values)
        var doc = SwitchDocument(
            createdAt: startedAt,
            // The first file per camera (older readers). The full list is in videoSegments.
            files: Dictionary(uniqueKeysWithValues: roles.map { ($0.rawValue, "\($0.rawValue).mov") }),
            video: .init(width: format.width, height: format.height, fps: format.fps),
            duration: duration,
            initialCamera: initialCamera,
            switches: switches,
            segments: SwitchDocument.segments(initial: initialCamera, switches: switches, duration: duration)
        )
        doc.videoSegments = Dictionary(uniqueKeysWithValues: videoSegments.map { ($0.key.rawValue, $0.value) })
        let finalFolder = currentFolder
        let logs = [switchLog, analysisLog, radarLog, eventLog, segmentLog]
        let wroteToBothPlaces = failedOver
        lock.unlock()

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(doc) {
            try? data.write(to: finalFolder.appendingPathComponent("switches.json"))
            // After a failover, also leave a copy on the drive if it's back.
            if wroteToBothPlaces && StorageLocation.isReachable(primaryFolder) {
                try? data.write(to: primaryFolder.appendingPathComponent("switches.json"))
            }
        }
        logs.forEach { $0.close() }

        let group = DispatchGroup()
        for writer in currentWriters {
            group.enter()
            writer.finish(at: endTime) { group.leave() }
        }
        group.enter()
        finishing.notify(queue: .global()) { group.leave() } // files closed after a resolution change
        group.notify(queue: .main) { completion(finalFolder) }
    }

    private func writeSessionInfo(configuration: CaptureConfiguration, directorConfig: DirectorConfig) {
        let info: [String: Any] = [
            "startedAt": ISO8601DateFormatter().string(from: startedAt),
            "format": ["width": format.width, "height": format.height, "fps": format.fps],
            "wideDevice": configuration.pair.wide.localizedName,
            "teleDevice": configuration.pair.tele.localizedName,
            "cameras": configuration.roles.map(\.rawValue),
            "opticalZoomRatio": configuration.opticalZoomRatio,
            "hardwareCost": configuration.hardwareCost,
            "systemPressureCost": configuration.systemPressureCost,
            "director": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(directorConfig))) ?? [:],
        ]
        if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
            sessionInfo = data
            try? data.write(to: primaryFolder.appendingPathComponent("session.json"))
        }
    }
}

private struct SessionEvent: Encodable {
    let t: Double
    let kind: String
    let message: String
    let wide: String?
    let tele: String?
    /// kind "live": the whole live score, and seconds from the scorer's tap to this phone.
    var live: ScoreBugState? = nil
    var tapToCamera: Double? = nil
    /// kind "live": what the time was set from ("radar", "estimated", "tap", "arrival"), and the
    /// radar reading of the pitch it was matched to (seconds on the timeline).
    var timedFrom: String? = nil
    var pitchT: Double? = nil
}

private struct AnalysisRecord: Encodable {
    let t: Double
    let features: FrameFeatures
    let state: String
    let program: CameraRole
    /// What the director thought on this frame (DirectorLab's overlay explains cuts with it).
    let why: DirectorTrace?
}
