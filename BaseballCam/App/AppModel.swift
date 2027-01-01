import AVFoundation
import Combine
import SwiftUI
import UIKit

/// Simple lock-protected box for state shared between the capture, analysis and main queues.
final class Locked<T> {
    private var value: T
    private let lock = NSLock()
    init(_ value: T) { self.value = value }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ newValue: T) { lock.lock(); value = newValue; lock.unlock() }
    @discardableResult
    func mutate<R>(_ body: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return body(&value) }
}

/// Orchestrates capture → (recording, director, stream). UI-facing state is published on main.
final class AppModel: NSObject, ObservableObject {
    // MARK: Published UI state

    @Published var settings: AppSettings {
        didSet { settingsChanged(from: oldValue) }
    }
    @Published private(set) var setupError: String?
    @Published private(set) var configuration: CaptureConfiguration?
    @Published private(set) var isRecording = false
    @Published private(set) var isFinishing = false
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var programCamera: CameraRole = .tele
    @Published private(set) var playState: PlayState = .resting
    @Published private(set) var mode: DirectorMode = .auto
    @Published private(set) var streamState: YouTubeStreamer.State = .idle
    @Published private(set) var motionRatio: Double = 0
    @Published private(set) var people = 0
    @Published private(set) var movers = 0
    @Published private(set) var switchCount = 0
    @Published private(set) var droppedFrames: [CameraRole: Int] = [:]
    @Published private(set) var thermal: ProcessInfo.ThermalState = .nominal
    @Published private(set) var pressure: AVCaptureDevice.SystemPressureState.Level = .nominal
    @Published private(set) var freeSpaceGB: Double = 0
    /// What stream viewers see right now (lags the director when the stream is delayed).
    @Published private(set) var onAirCamera: CameraRole?
    @Published var lastMessage: String?
    /// Last pitch speed for the HUD, e.g. "72 mph".
    @Published private(set) var lastPitch: String?

    let camera = MultiCamController()
    let radar = RadarManager()
    /// The live score from PitchTracker (polls its sheet script).
    let liveScore = LiveScoreClient()
    /// Sends each pitch's radar speed and the stream's video to the sheet, with the camera code
    /// pasted in Settings › Live score (a team dashboard link can only read).
    let sheetOutbox = SheetOutbox()
    /// Google sign-in: creates a titled YouTube broadcast for each game.
    let youtube = YouTubeAccount()
    /// Creating the game's YouTube broadcast before going live.
    @Published private(set) var isPreparingStream = false
    /// The YouTube broadcast of the stream that's running (nil: the stream key's own default).
    private(set) var currentBroadcastID: String?
    /// The app created `currentBroadcastID` (a video made in YouTube Studio is never deleted).
    private var currentBroadcastOwned = false
    /// A video the app made that still needs its thumbnail (see `makeThumbnail`).
    private var thumbnailWanted: String?
    /// The YouTube video this phone streams to and when its second 0 was filmed (the first frame
    /// sent; the earliest, if the stream reconnected). `sheetOutbox` writes it to the sheet with the
    /// live game's id, which links the video to the game on the team dashboard.
    private struct StreamVideo: Equatable {
        var id: String
        var startedAt: Date
    }
    private var streamVideo: StreamVideo?
    /// When the stream last failed (gave up reconnecting). Going live within 20 min of that continues the same game.
    private var streamFailedAt: Date?
    /// What's drawn over the stream and the recordings: live score and pitch speeds.
    let overlay = OverlayTimeline()
    /// When the pitch speed and the count appear, and which radar readings are pitches. Main queue.
    private let pitchTiming = PitchTiming()
    private let streamLayers = Locked(OverlayTimeline.Layers(live: false, speed: true))
    private let recordLayers = Locked(OverlayTimeline.Layers(live: false, speed: true))
    let storage = StorageLocation()
    /// "iPhone" or the drive name, for the HUD.
    @Published private(set) var recordingLocationLabel = "iPhone"
    private(set) lazy var governor = ThermalGovernor(camera: camera)
    /// Current format per camera, e.g. [.wide: 4K30, .tele: 1080p30] (changes when hot).
    @Published private(set) var cameraTiers: [CameraRole: FormatTier] = [:]
    @Published private(set) var thermalSteps: [String] = []
    private var analysisReduced = false

    // MARK: Pipeline (non-main)

    private let analyzer: FrameAnalyzer
    /// Under `directorLock`.
    private var director: DirectorEngine
    private let directorLock = NSLock()
    private let streamer = YouTubeStreamer()
    private let recording = Locked<RecordingSession?>(nil)
    private let liveProgram = Locked<CameraRole>(.tele)
    /// Non-nil while streaming with a delay > 0.
    private let delayBuffer = Locked<StreamDelayBuffer?>(nil)
    /// False with a single camera: there's nothing to switch to, so the director's Vision analysis is skipped.
    private let analyzeFrames = Locked(true)
    private var hudTimer: Timer?
    private(set) lazy var scheduler = GameScheduler(model: self)
    /// Settings › Speed test: could this phone detect pitches live?
    private(set) lazy var speedTest = SpeedTestRunner(model: self)
    /// The pitch detector it runs while filming; nil when no test is running.
    private let pitches = Locked<LivePitches?>(nil)
    /// False while the director that decides per pitch is chosen: it has its own, lighter analysis, and the old one stops altogether.
    private let oldDirector = Locked(true)
    var analysesPicture: Bool { analyzeFrames.get() && oldDirector.get() }

    func watchPitches(_ test: LivePitches?) {
        if test != nil { endCutsByPitch() }
        analyzer.recordBoxes = test.map { $0.detector != nil && !$0.analyses } ?? false
        pitches.set(test)
        // Back to deciding by pitch, if a recording goes on after the test.
        if test == nil { DispatchQueue.main.async { self.updateCutsByPitch() } }
    }

    /// Decides the cuts once per pitch while recording, if that's on in Settings; otherwise nil. Under `directorLock`.
    private var byPitch: PitchDirector?
    /// The detector that tells it about the pitches. Main thread.
    private var gamePitches: LivePitches?

    /// Starts or stops deciding by pitch, whichever is due. Main thread.
    private func updateCutsByPitch() {
        oldDirector.set(!settings.cutByPitch)
        let due = settings.cutByPitch && isRecording && analyzeFrames.get()
        guard due else { return endCutsByPitch() }
        guard gamePitches == nil, pitches.get() == nil else { return }
        do {
            let judge = try PitchFiles.plays()
            let live = try LivePitches(detector: .video, analyses: true, onField: true)
            live.slower = analysisReduced
            live.onFeatures = { [weak self] f in self?.handleFeatures(f) }
            live.onPitch = { [weak self] t in
                guard let self else { return }
                self.directorLock.lock()
                self.byPitch?.pitch(at: t)
                self.directorLock.unlock()
            }
            directorLock.lock()
            byPitch = PitchDirector(judge: judge, resting: settings.director.restingCamera, mode: director.mode, on: liveProgram.get())
            directorLock.unlock()
            gamePitches = live
            pitches.set(live)
        } catch {
            oldDirector.set(true)
            lastMessage = "Can't decide by pitch, so the old director does: \(error.localizedDescription)"
        }
    }

    /// Hands the cuts back to the other director.
    private func endCutsByPitch() {
        guard let live = gamePitches else { return }
        gamePitches = nil
        live.stop()
        pitches.set(nil)
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        directorLock.lock()
        let last = byPitch
        byPitch = nil
        var decision: DirectorDecision?
        if let last {
            director = DirectorEngine(config: settings.director)     // what it last saw may be hours old
            _ = director.setMode(last.mode, at: now)
            if director.programCamera != last.programCamera {
                decision = DirectorDecision(camera: director.programCamera, hostTime: now, cutHostTime: now, reason: "settings", confidence: 1, isManual: true)
            }
        }
        directorLock.unlock()
        if let decision { apply(decision) }
    }
    private var uiThrottle: Double = 0

    override init() {
        let settings = AppSettings.load()
        self.settings = settings
        analyzer = FrameAnalyzer(config: settings.director)
        director = DirectorEngine(config: settings.director)
        super.init()

        programCamera = director.programCamera
        liveProgram.set(director.programCamera)

        camera.delegate = self
        camera.onSystemPressureChange = { [weak self] level in
            DispatchQueue.main.async {
                self?.pressure = level
                self?.governor.updatePressure(level)
            }
        }
        governor.settings = settings.thermal
        governor.setReducedAnalysis = { [weak self] reduced in
            self?.analysisReduced = reduced
            self?.applyAnalyzerConfig()
        }
        governor.onChange = { [weak self] message, steps in
            guard let self else { return }
            self.lastMessage = message
            self.thermalSteps = steps.map(\.description)
            self.cameraTiers = self.camera.currentTiers
            self.recording.get()?.recordEvent(kind: "thermal", message: message, tiers: self.camera.currentTiers)
        }
        camera.onRuntimeError = { [weak self] error in
            DispatchQueue.main.async { self?.lastMessage = "Camera error: \(error.localizedDescription)" }
        }
        analyzer.onFeatures = { [weak self] f in self?.handleFeatures(f) }
        radar.settings = settings.radar
        pitchTiming.config = settings.radar.timingConfig
        radar.onReading = { [weak self] speed, unit, host, raw in
            self?.handleRadar(speed: speed, unit: unit, hostTime: host, raw: raw)
        }
        updateOverlayLayers()
        // A new count is shown shortly after the pitch speed (timed from the radar reading of that
        // pitch), or else from the scorer's tap. It can be dated back only as far as the stream delay
        // allows: older frames have already gone out.
        liveScore.onChange = { [weak self] state, tapTime, now, delay in
            guard let self else { return }
            let timing = self.pitchTiming.liveChange(state, tapTime: tapTime, now: now)
            let maxBackdate = self.isStreaming ? max(0, self.settings.stream.delaySeconds - 0.5) : 0
            let at = max(timing.at, now - maxBackdate)
            self.overlay.setLive(state, at: at)
            self.recording.get()?.recordLive(state, at: at, delay: delay, timing: timing)
            self.sendToSheet(state, timing: timing, now: now)
        }
        liveScore.configure(settings.liveScore)
        sheetOutbox.configure(ViewerLink.parse(settings.liveScore.link))
        youtube.currentStreamKey = { [weak self] in self?.settings.stream.streamKey ?? "" }
        youtube.useStream = { [weak self] stream in
            guard let self else { return }
            self.settings.stream.serverURL = stream?.url ?? StreamSettings().serverURL
            self.settings.stream.streamKey = stream?.key ?? ""
        }
        youtube.configure(settings.youtube)
        streamer.onFirstFrame = { [weak self] pts in
            let hostNow = CMClockGetTime(CMClockGetHostTimeClock()).seconds
            let filmed = Date().addingTimeInterval(pts.seconds - hostNow)
            DispatchQueue.main.async { self?.streamStarted(filmedAt: filmed) }
        }
        StreamLog.shared.onEvent = { [weak self] kind, message in
            guard let self else { return }
            self.recording.get()?.recordEvent(kind: "stream", message: "\(kind): \(message)", tiers: self.camera.currentTiers)
        }
        streamer.onStateChange = { [weak self] s in
            StreamLog.shared.write("state", s.label)
            self?.streamState = s
            if case .failed = s { self?.delayBuffer.set(nil); self?.streamFailedAt = Date() }
        }

        oldDirector.set(!settings.cutByPitch)
        hudTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.refreshHUD() }
    }

    // MARK: - Lifecycle

    func startCamera() {
        Task {
            guard await MultiCamController.requestPermissions() else {
                await MainActor.run { self.setupError = "Camera and microphone access are required. Enable them in Settings." }
                return
            }
            configureCamera()
        }
    }

    /// Tells the analyser roughly where the zoom picture sits in the wide one (it refines that itself).
    private func updateTeleNominal() {
        analyzer.teleNominal = configuration.flatMap {
            TeleView.nominalRegion(opticalRatio: $0.opticalZoomRatio, wideZoom: settings.wideZoom, teleZoom: settings.teleZoom)
        }
    }

    private func configureCamera() {
        let wideLens = settings.wideLens
        let quality = settings.quality
        let setup = settings.cameraSetup
        let wideZoom = settings.wideZoom
        let teleZoom = settings.teleZoom
        DispatchQueue.main.async { self.governor.reset() } // touches UIScreen: main thread only
        camera.sessionQueue.async {
            do {
                let config = try self.camera.configure(wideLens: wideLens, quality: quality, setup: setup)
                self.camera.session.startRunning()
                self.camera.setZoom(CGFloat(wideZoom), for: .wide)
                self.camera.setZoom(CGFloat(teleZoom), for: .tele)
                DispatchQueue.main.async {
                    self.configuration = config
                    self.setupError = nil
                    self.updateTeleNominal()
                    self.applyCameraSetup(config)
                }
            } catch {
                DispatchQueue.main.async { self.setupError = error.localizedDescription }
            }
        }
    }

    /// One camera: pin the program to it (no auto switching, no analysis). Both: back to the auto director.
    private func applyCameraSetup(_ config: CaptureConfiguration) {
        analyzeFrames.set(config.single == nil)
        if let single = config.single {
            setMode(single == .wide ? .wide : .tele)
        } else if mode != .auto {
            setMode(.auto)
        }
    }

    // MARK: - User actions

    func toggleRecording() {
        isRecording ? stopRecording() : startRecording()
    }

    func startRecording() {
        speedTest.cancelClip(why: "Stopped: a recording started.") // it has the cameras off
        guard let configuration, !isRecording, !isFinishing else { return }
        let target = storage.recordingTarget(preferDrive: settings.recordToDrive)
        if let warning = target.warning { lastMessage = warning }
        do {
            let session = try RecordingSession(
                configuration: configuration,
                initialCamera: liveProgram.get(),
                directorConfig: settings.director,
                root: target.root,
                onDrive: target.onDrive,
                fallbackRoot: StorageLocation.internalRoot
            )
            let overlay = self.overlay, layers = recordLayers
            session.overlayImage = { t, height in overlay.image(at: t, height: height, layers: layers.get()) }
            session.onFailover = { [weak self] in
                self?.lastMessage = "Drive disconnected: recording continues on the iPhone. Nothing was lost up to the last few seconds."
            }
            DropCounter.shared.reset()
            recording.set(session)
            isRecording = true
            switchCount = 0
            updateCutsByPitch()
            UIApplication.shared.isIdleTimerDisabled = true
        } catch {
            lastMessage = "Could not start recording: \(error.localizedDescription)"
        }
    }

    /// While live, the recording can't be stopped on its own: every stream is also saved.
    func stopRecording() {
        guard !isStreaming else {
            lastMessage = "End the stream first: a stream is always recorded too."
            return
        }
        guard let session = recording.get() else { return }
        recording.set(nil)
        isRecording = false
        isFinishing = true
        updateCutsByPitch()
        session.stop { [weak self] folder in
            self?.isFinishing = false
            self?.lastMessage = "Saved \(folder.lastPathComponent)"
            if let error = session.writerError { self?.lastMessage = "Saved with error: \(error.localizedDescription)" }
            self?.updateIdleTimer()
        }
    }

    func toggleStreaming() {
        if isStreaming { stopStreaming() } else { startStreaming(broadcastID: nil, owned: false) }
    }

    /// Asks before going live with a title: signed in with Google, and no broadcast already made by a scheduled start.
    var asksForTitle: Bool {
        endStaleBroadcast()
        return youtube.isSignedIn && currentBroadcastID == nil
            && !(settings.schedule.armed && settings.schedule.broadcastID != nil)
    }

    /// A title for the game: the teams from the live score (or the team for Live BP), else the last one used.
    func suggestedTitle(for date: Date) -> String {
        let day = date.formatted(.dateTime.day().month(.abbreviated).year())
        if let state = liveScore.state, state.isBp {
            let team = state.team?.name ?? state.team?.short ?? ""
            return team.isEmpty ? "Live BP · \(day)" : "\(team) Live BP · \(day)"
        }
        if let state = liveScore.state, let away = state.away?.name ?? state.away?.short,
           let home = state.home?.name ?? state.home?.short, !away.isEmpty, !home.isEmpty {
            return "\(away) vs \(home) · \(day)"
        }
        return settings.youtube.lastTitle
    }

    /// Creates the game's YouTube broadcast with this title, then goes live.
    /// If YouTube can't be reached, goes live anyway on the stream key's own settings.
    func goLive(title: String) {
        guard !isStreaming, !isPreparingStream else { return }
        guard !settings.stream.streamKey.isEmpty || youtube.isSignedIn else {
            lastMessage = "Add your YouTube stream key in Settings first."
            return
        }
        // Back on air after a failed connection: same game, same broadcast.
        endStaleBroadcast()
        if currentBroadcastID != nil {
            startStreaming(broadcastID: nil, owned: false)
            return
        }
        // A scheduled start already set one up: use it, so it isn't left behind.
        if settings.schedule.armed, let id = settings.schedule.broadcastID {
            let owned = settings.schedule.ownsBroadcast
            settings.schedule.broadcastID = nil
            startStreaming(broadcastID: id, owned: owned)
            return
        }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { settings.youtube.lastTitle = trimmed }
        isPreparingStream = true
        StreamLog.shared.write("go-live", "new video \"\(trimmed)\"", [
            "signedIn": youtube.isSignedIn, "privacy": settings.youtube.privacy,
            "liveGame": liveScore.state?.gameId ?? "",
        ])
        Task {
            var id: String?
            var problem: String?
            do {
                id = try await youtube.createBroadcast(title: trimmed, start: Date())
                StreamLog.shared.write("video-created", id ?? "", ["video": id ?? ""])
            } catch {
                problem = error.localizedDescription
                StreamLog.shared.write("video-not-created", problem ?? "", [:])
            }
            await MainActor.run {
                self.isPreparingStream = false
                self.startStreaming(broadcastID: id, owned: true)
                if let problem { self.lastMessage = "No title set (\(problem)). Live on the stream key's own settings." }
            }
        }
    }

    /// Goes live on a game already on the channel (made in YouTube Studio, e.g. both games of a
    /// double-header days ahead). It's tied to this phone's stream key first. If that fails, nothing starts.
    func goLive(existing id: String) {
        guard !isStreaming, !isPreparingStream else { return }
        guard !settings.stream.streamKey.isEmpty || youtube.isSignedIn else {
            lastMessage = "Add your YouTube stream key in Settings first."
            return
        }
        endStaleBroadcast()
        if let old = currentBroadcastID, old != id {
            let owned = currentBroadcastOwned, youtube = self.youtube
            currentBroadcastID = nil
            Task { await youtube.end(old, deleteIfUnused: owned) }
        }
        isPreparingStream = true
        StreamLog.shared.write("go-live", "existing video \(id)", ["video": id, "signedIn": youtube.isSignedIn])
        Task {
            var problem: String?
            do {
                try await youtube.prepare(id)
            } catch {
                problem = error.localizedDescription
                StreamLog.shared.write("not-live", problem ?? "", ["video": id])
            }
            await MainActor.run {
                self.isPreparingStream = false
                if let problem {
                    self.lastMessage = "Not live: \(problem)"
                } else {
                    self.startStreaming(broadcastID: id, owned: false)
                }
            }
        }
    }

    func startStreaming(broadcastID: String?, owned: Bool) {
        guard !isStreaming else { return }
        guard !settings.stream.streamKey.isEmpty else {
            lastMessage = "Add your YouTube stream key in Settings first."
            StreamLog.shared.write("not-live", "no stream key", ["video": broadcastID ?? ""])
            if let broadcastID, owned { Task { await youtube.delete(broadcastID) } }
            return
        }
        // Every stream is also saved: recording starts with it (or carries on if already running).
        if !isRecording { startRecording() }
        guard isRecording else {
            lastMessage = "Not live: recording couldn't start, and a stream is always recorded too."
            StreamLog.shared.write("not-live", "recording didn't start", ["video": broadcastID ?? ""])
            if let broadcastID, owned { Task { await youtube.delete(broadcastID) } }
            return
        }
        // After a failed connection, going live again carries on the same game.
        endStaleBroadcast()
        if let broadcastID {
            currentBroadcastID = broadcastID
            currentBroadcastOwned = owned
            // Only videos the app made: one made in YouTube Studio keeps the thumbnail set there.
            thumbnailWanted = owned && settings.youtube.autoThumbnail ? broadcastID : nil
        }
        streamFailedAt = nil
        let fps = configuration?.format.fps ?? 30
        let stream = settings.stream
        // Always go through the buffer (even with 0 s delay): it scales both cameras to the
        // stream size, so the encoder never sees a size change, e.g. after a thermal step-down
        // leaves the two cameras at different resolutions.
        let buffer = StreamDelayBuffer(delay: max(0, stream.delaySeconds), width: stream.width, height: stream.height,
                                       fps: fps, initialCamera: liveProgram.get())
        let streamer = self.streamer
        let overlay = self.overlay, layers = streamLayers
        buffer.overlayImage = { t, height in overlay.image(at: t, height: height, layers: layers.get()) }
        buffer.onVideo = { streamer.appendVideo($0) }
        buffer.onAudio = { streamer.appendAudio($0, when: $1) }
        delayBuffer.set(buffer)
        StreamLog.shared.write("start", currentBroadcastID.map { "to video \($0)" } ?? "with no video (the stream key's own settings)", [
            "video": currentBroadcastID ?? "", "server": stream.serverURL, "key": StreamLog.keyHint(stream.streamKey),
            "delay": stream.delaySeconds, "fps": fps, "size": "\(stream.width)x\(stream.height)", "kbps": stream.videoBitrateKbps,
        ])
        streamer.start(settings: stream, fps: fps)
        UIApplication.shared.isIdleTimerDisabled = true
        if let id = currentBroadcastID { watchVideo(id) }
    }

    /// The stream (re)connected: its first frame was filmed at `filmedAt`. A reconnect to the same
    /// video keeps the earlier start; a video the app couldn't name (no broadcast) isn't reported.
    private func streamStarted(filmedAt: Date) {
        guard isStreaming, let id = currentBroadcastID else { return }
        StreamLog.shared.write("first-frame", "filmed at \(ISO8601DateFormatter().string(from: filmedAt))", ["video": id])
        if thumbnailWanted == id {
            thumbnailWanted = nil
            makeThumbnail(id, date: filmedAt)
        }
        if let known = streamVideo, known.id == id, known.startedAt <= filmedAt { return }
        streamVideo = StreamVideo(id: id, startedAt: filmedAt)
        reportStreamVideo()
    }

    /// The pitch's radar speed (when `PitchTiming` matched a reading to the pitch this change added),
    /// and the stream's video, once there's a live game to link it to. `now` is the host time the
    /// change arrived.
    private func sendToSheet(_ state: ScoreBugState?, timing: PitchTiming.LiveTiming, now: Double) {
        guard let state, state.off != true, let game = state.gameId, !game.isEmpty else { return }
        if let reading = timing.reading, let pitch = state.pitchId, !pitch.isEmpty {
            let measured = Date().addingTimeInterval(reading.t - now)
            sheetOutbox.addSpeed(.init(pitchId: pitch, gameId: game, mph: (reading.mph * 10).rounded() / 10,
                                       measuredAt: (measured.timeIntervalSince1970 * 1000).rounded()))
        }
        reportStreamVideo()
    }

    private func reportStreamVideo() {
        guard let video = streamVideo, let state = liveScore.state, state.off != true,
              let game = state.gameId, !game.isEmpty else { return }
        sheetOutbox.setVideo(.init(id: video.id, startedAt: (video.startedAt.timeIntervalSince1970 * 1000).rounded(), gameId: game))
    }

    /// A few seconds into the stream, takes the frame viewers are seeing (graphic included), writes
    /// the video's title and date on it, and sets it as the video's thumbnail. Without one, YouTube
    /// shows the channel's picture until the video ends.
    private func makeThumbnail(_ id: String, date: Date) {
        let youtube = self.youtube, buffer = self.delayBuffer
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard let self, await MainActor.run(body: { self.isStreaming && self.currentBroadcastID == id }),
                  let stream = buffer.get() else { return }
            let frame: CGImage? = await withCheckedContinuation { done in
                let once = Locked(false)
                stream.grabFrame { image in
                    if once.mutate({ let first = !$0; $0 = true; return first }) { done.resume(returning: image) }
                }
                // No frame within 5 s (the stream stopped): give up.
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                    if once.mutate({ let first = !$0; $0 = true; return first }) { done.resume(returning: nil) }
                }
            }
            guard let frame else {
                StreamLog.shared.write("thumbnail", "no frame from the stream", ["video": id])
                return
            }
            do {
                var title = try await youtube.title(of: id)
                if title.isEmpty { title = "Baseball" }
                guard let jpeg = Thumbnail.jpeg(frame: frame, title: title, date: date) else {
                    StreamLog.shared.write("thumbnail", "couldn't make the picture", ["video": id])
                    return
                }
                try await youtube.setThumbnail(id, jpeg: jpeg)
                StreamLog.shared.write("thumbnail", "set (\(jpeg.count / 1000) kB)", ["video": id])
            } catch {
                StreamLog.shared.write("thumbnail", "not set: \(error.localizedDescription)", ["video": id])
                await MainActor.run { self.lastMessage = "No thumbnail (\(error.localizedDescription))." }
            }
        }
    }

    /// Asks YouTube how the video and its stream key are doing, 20 s and 60 s after going live and then
    /// every 2 minutes while streaming to it, and logs it. If the video still hasn't started after a
    /// minute, says why on screen: YouTube isn't receiving this phone's stream, or it is but hasn't
    /// started the video.
    private func watchVideo(_ id: String) {
        let youtube = self.youtube
        Task { [weak self] in
            var warned = false
            for (n, wait) in ([20.0, 40.0] + Array(repeating: 120.0, count: 300)).enumerated() {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                guard let self, await MainActor.run(body: { self.isStreaming && self.currentBroadcastID == id }) else { return }
                do {
                    let s = try await youtube.videoState(id)
                    StreamLog.shared.write("youtube", "video \(s.lifecycle), key \(s.streamStatus)" + (s.health.isEmpty ? "" : " (\(s.health))"), [
                        "video": id, "lifecycle": s.lifecycle, "streamStatus": s.streamStatus, "health": s.health,
                        "issue": s.issue, "key": s.key,
                    ])
                    let started = ["live", "liveStarting", "testing", "testStarting"].contains(s.lifecycle)
                    if n >= 1, !started, !warned {
                        warned = true
                        let why = s.streamStatus == "active"
                            ? "YouTube is receiving the stream but hasn't started the video (it's \(s.lifecycle))."
                            : "YouTube isn't receiving this phone's stream (key \(s.key): \(s.streamStatus))."
                        await MainActor.run { self.lastMessage = why + (s.issue.isEmpty ? "" : " \(s.issue)") }
                    }
                } catch {
                    StreamLog.shared.write("youtube", "couldn't ask: \(error.localizedDescription)", ["video": id])
                }
            }
        }
    }

    /// A broadcast left over from a stream that failed long ago belongs to an earlier game: end it.
    private func endStaleBroadcast() {
        guard !isStreaming, let id = currentBroadcastID, let failed = streamFailedAt,
              Date().timeIntervalSince(failed) > 20 * 60 else { return }
        currentBroadcastID = nil
        streamVideo = nil
        let youtube = self.youtube, owned = currentBroadcastOwned
        Task { await youtube.end(id, deleteIfUnused: owned) }
    }

    /// Ends the stream, and the game's YouTube broadcast with it.
    func stopStreaming() {
        StreamLog.shared.write("stop", "End stream", ["video": currentBroadcastID ?? ""])
        streamer.stop()
        streamState = .idle // the streamer reports it a moment later; recording can be stopped right away
        streamVideo = nil
        delayBuffer.set(nil)
        onAirCamera = nil
        updateIdleTimer()
        if let id = currentBroadcastID {
            currentBroadcastID = nil
            let youtube = self.youtube, owned = currentBroadcastOwned
            // YouTube's own auto-stop is off (a dropped connection would end the game), so end it here.
            Task { await youtube.end(id, deleteIfUnused: owned) }
        }
    }

    func setMode(_ newMode: DirectorMode) {
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        directorLock.lock()
        let decision: DirectorDecision?
        if let byPitch { decision = byPitch.setMode(newMode, at: now) } else { decision = director.setMode(newMode, at: now) }
        directorLock.unlock()
        mode = newMode
        if let decision { apply(decision) }
    }

    /// Tapping the picture-in-picture forces that camera (manual mode).
    func forceCamera(_ role: CameraRole) {
        setMode(role == .wide ? .wide : .tele)
    }

    // MARK: - Director

    /// Analysis queue.
    private func handleFeatures(_ features: FrameFeatures) {
        var f = features
        if f.personBoxes != nil {              // only there for the pitch detector: the recording's log stays small
            pitches.get()?.analysis(features)
            f.personBoxes = nil; f.teleRegion = nil; f.teleSamples = nil
        }
        directorLock.lock()
        let decisions: [DirectorDecision], state: PlayState, program: CameraRole, why: DirectorTrace?, ratio: Double
        var judged: [(t: Double, chance: Double)] = []
        if let byPitch {
            let before = byPitch.judged.count
            decisions = byPitch.process(f)
            judged = Array(byPitch.judged.dropFirst(before))
            (state, program, why, ratio) = (byPitch.state, byPitch.programCamera, byPitch.lastTrace, byPitch.lastMotionRatio)
        } else {
            decisions = director.process(f).map { [$0] } ?? []
            (state, program, why, ratio) = (director.state, director.programCamera, director.lastTrace, director.lastMotionRatio)
        }
        directorLock.unlock()

        for d in decisions { apply(d) }
        for j in judged {
            recording.get()?.recordEvent(kind: "pitch", message: String(format: "%.1f s ago, %.0f%% chance of a play", f.hostTime - j.t, j.chance * 100), tiers: camera.currentTiers)
        }
        recording.get()?.recordAnalysis(f, state: state.rawValue, program: program, why: why)

        // HUD update at most ~4x/sec.
        if f.hostTime - uiThrottle > 0.25 {
            uiThrottle = f.hostTime
            DispatchQueue.main.async {
                self.playState = state
                self.motionRatio = ratio
                self.people = f.people
                self.movers = f.movers
            }
        }
    }

    private func apply(_ decision: DirectorDecision) {
        liveProgram.set(decision.camera)
        delayBuffer.get()?.addCut(at: decision.cutHostTime, camera: decision.camera)
        recording.get()?.record(decision)
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: 0.2)) { self.programCamera = decision.camera }
            if self.isRecording { self.switchCount += decision.isVeto ? -1 : 1 }
        }
    }

    // MARK: - Radar

    /// Main queue (CoreBluetooth delivers on main).
    /// Every reading is logged; only pitches are shown (not the ball off the bat, the throw back, or a
    /// glitch: see PitchTiming), a moment after the reading so the ball has reached the catcher.
    private func handleRadar(speed: Double, unit: SpeedUnit, hostTime: Double, raw: Data) {
        let verdict = pitchTiming.radarReading(speed: speed, unit: unit, at: hostTime)
        if let showAt = verdict.showAt {
            let text = SpeedBadge.label(speed: speed, unit: unit)
            lastPitch = text
            // Shown on the stream and/or in the files according to the radar settings (see updateOverlayLayers).
            overlay.addSpeed(text, at: showAt, duration: settings.radar.badgeSeconds)
        }
        recording.get()?.recordRadar(speed: speed, unit: unit, hostTime: hostTime, raw: raw,
                                     burnedIn: verdict.showAt != nil && settings.radar.showInRecording,
                                     verdict: verdict)
    }

    /// Which graphics go on the stream and into the files.
    private func updateOverlayLayers() {
        streamLayers.set(OverlayTimeline.Layers(live: settings.liveScore.enabled, speed: settings.radar.showOnStream))
        recordLayers.set(OverlayTimeline.Layers(live: settings.liveScore.enabled && settings.liveScore.showInRecording,
                                                speed: settings.radar.showInRecording))
    }

    // MARK: - Settings

    private func settingsChanged(from old: AppSettings) {
        settings.save()
        if settings.radar != old.radar { radar.settings = settings.radar; pitchTiming.config = settings.radar.timingConfig }
        if settings.liveScore != old.liveScore {
            liveScore.configure(settings.liveScore)
            sheetOutbox.configure(ViewerLink.parse(settings.liveScore.link))
        }
        if settings.youtube != old.youtube { youtube.configure(settings.youtube) }
        if settings.radar != old.radar || settings.liveScore != old.liveScore { updateOverlayLayers() }
        if settings.director != old.director {
            applyAnalyzerConfig()
            directorLock.lock(); director.config = settings.director; directorLock.unlock()
        }
        if settings.cutByPitch != old.cutByPitch { updateCutsByPitch() }
        if settings.thermal != old.thermal { governor.settings = settings.thermal }
        if settings.wideZoom != old.wideZoom { camera.setZoom(CGFloat(settings.wideZoom), for: .wide) }
        if settings.teleZoom != old.teleZoom { camera.setZoom(CGFloat(settings.teleZoom), for: .tele) }
        if settings.wideZoom != old.wideZoom || settings.teleZoom != old.teleZoom { updateTeleNominal() }
        if (settings.wideLens != old.wideLens || settings.quality != old.quality || settings.cameraSetup != old.cameraSetup)
            && !isRecording && !isStreaming {
            configuration = nil
            configureCamera()
        }
    }

    /// The analyzer uses the director settings, at half rate while the phone is hot.
    private func applyAnalyzerConfig() {
        var config = settings.director
        if analysisReduced { config.analysisFPS = max(2, config.analysisFPS / 2) }
        analyzer.config = config
        gamePitches?.slower = analysisReduced
    }

    // MARK: - HUD

    private func refreshHUD() {
        scheduler.tick()
        elapsed = recording.get()?.elapsed ?? 0
        onAirCamera = delayBuffer.get()?.onAirCamera
        droppedFrames = DropCounter.shared.snapshot()
        thermal = ProcessInfo.processInfo.thermalState
        cameraTiers = camera.currentTiers
        // The small copy of the graphic on this screen shows the pitch speed when the stream does.
        let hostNow = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        liveScore.setPreviewSpeed(settings.radar.showOnStream ? overlay.speed(at: hostNow) : nil)
        // Free space where the recording goes (the drive, if chosen and plugged in).
        let session = recording.get()
        if let session, session.isWritingToDrive, !StorageLocation.isReachable(session.folder) {
            session.requestFailover() // drive unplugged: the next frame continues on the iPhone
        }
        let place: URL
        if let session {
            place = session.folder
            recordingLocationLabel = session.isWritingToDrive ? (storage.driveFolderName ?? "Drive") : "iPhone"
        } else {
            let target = storage.recordingTarget(preferDrive: settings.recordToDrive)
            place = target.root
            recordingLocationLabel = target.onDrive ? (storage.driveFolderName ?? "Drive") : "iPhone"
        }
        freeSpaceGB = StorageLocation.freeSpaceGB(at: place)
            ?? StorageLocation.freeSpaceGB(at: URL(fileURLWithPath: NSHomeDirectory())) ?? 0
    }

    var isStreaming: Bool {
        switch streamState { case .idle, .failed: return false; default: return true }
    }

    /// Keep the screen from auto-locking while recording, streaming or waiting for a scheduled start.
    func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = isRecording || isStreaming || settings.schedule.armed || speedTest.running != nil
    }

    /// Seconds of hindsight the director needs for its back-dated cuts and vetoes to reach the stream.
    var requiredStreamDelay: Double {
        let d = settings.director
        let ballInPlayLookback = d.triggerHold + d.cutLeadTime + d.vetoWindow
        let deadBallLookback = 0.5 * d.settleHold
        // By pitch: a play is known 2.5 s after the ball reached the plate, and the zoom shot before a pitch begins 1.5 s earlier.
        return max(ballInPlayLookback, deadBallLookback, settings.cutByPitch ? 4 : 0) + 0.3
    }

    /// Rough storage use for all files (one per camera in use), in GB per hour.
    var estimatedGBPerHour: Double {
        guard let configuration else { return 0 }
        let f = configuration.format
        let bitsPerSecondPerCamera = Double(f.width) * Double(f.height) * f.fps * 0.12
        return Double(configuration.roles.count) * bitsPerSecondPerCamera * 3600 / 8 / 1_000_000_000
    }
}

extension AppModel: MultiCamControllerDelegate {
    func multiCam(_ controller: MultiCamController, didOutputVideo sampleBuffer: CMSampleBuffer, role: CameraRole) {
        recording.get()?.appendVideo(sampleBuffer, role: role)
        let test = pitches.get()
        // Once is enough: a speed test on a clip does the director's analysis itself, on the clip.
        if analysesPicture, !(test?.analyses ?? false) { analyzer.submit(sampleBuffer, role: role) }
        if let test {
            // The detector watches the wide camera, or the only one.
            if !test.playsClip, role == .wide || !analyzeFrames.get(), let buffer = sampleBuffer.imageBuffer {
                test.submit(buffer, time: sampleBuffer.presentationTimeStamp.seconds)
            } else {
                test.count()
            }
        }
        if let buffer = delayBuffer.get() {
            // Delayed stream: keep both cameras, pick with hindsight on the way out.
            buffer.pushVideo(sampleBuffer, role: role)
        } else if role == liveProgram.get() {
            streamer.appendVideo(sampleBuffer)
        }
    }

    func multiCam(_ controller: MultiCamController, didOutputAudio sampleBuffer: CMSampleBuffer) {
        recording.get()?.appendAudio(sampleBuffer)
        pitches.get()?.submitAudio(sampleBuffer)
        if let buffer = delayBuffer.get() {
            buffer.pushAudio(sampleBuffer)
        } else {
            streamer.appendAudio(sampleBuffer)
        }
    }
}
