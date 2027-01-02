import AVFoundation
import Combine
import os
import UIKit

/// Runs the live pitch detector and times it (Shared/SpeedTest.swift) on the phone: on a saved clip, or while filming.
/// Results go to Files › On My iPhone › BaseballCam › SpeedTest. Main thread only.
final class SpeedTestRunner: ObservableObject {
    enum Running: Equatable { case clip, filming }

    @Published private(set) var running: Running?
    @Published private(set) var progress = 0.0
    @Published private(set) var status = ""
    @Published private(set) var problem: String?
    /// The last result, or what there is so far while filming.
    @Published private(set) var result: SpeedResult?
    /// Finished results, newest first.
    @Published private(set) var files: [URL] = []

    private unowned let model: AppModel
    private var clip: ClipSpeedTest?
    private var scoped: URL?

    // While filming.
    private var live: LivePitches?
    private var player: ClipPlayer?
    private var liveResult: SpeedResult?
    private var sampler: ClipSpeedTest.Sampler?
    private var timer: Timer?
    private var until: Double?
    private var startedRecording = false
    private var lastDrops = 0, lost = 0, lastWhy: [String: Int] = [:], lastFrames = 0, lastPlayed = 0.0, memoryWarnings = 0
    private var lastWork = (due: 0, done: 0)
    private var lastSaved = 0.0
    private var file: URL?

    static var folder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("SpeedTest", isDirectory: true)
    }

    init(model: AppModel) {
        self.model = model
        UIDevice.current.isBatteryMonitoringEnabled = true
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            // iOS stops the cameras and the graphics chip there, so the numbers would mean nothing.
            self?.cancelClip(why: "Stopped: the app left the screen.")
            self?.stopFilming(note: "Stopped early: the app left the screen.")
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            self?.memoryWarnings += 1
        }
        reload()
    }

    func reload() {
        let all = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
        files = all.filter { $0.pathExtension == "json" && $0 != file }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    func delete(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        reload()
    }

    /// Heat at the start changes the result: say so before a test.
    var isWarm: Bool { SpeedMachine.heat > 0 }

    private func newFile(_ kind: String, _ detector: PitchVersion?) -> URL {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        let what = detector?.rawValue.replacingOccurrences(of: " ", with: "-") ?? "filming-only"
        return Self.folder.appendingPathComponent("speedtest-\(f.string(from: Date()))-\(kind)-\(what).json")
    }

    private static func battery(_ s: inout SpeedResult.Sample) {
        let d = UIDevice.current
        guard d.batteryLevel >= 0 else { return }
        s.battery = (Double(d.batteryLevel) * 100).rounded() / 100
        s.charging = d.batteryState == .charging || d.batteryState == .full
    }

    // MARK: - A saved clip

    func runClip(_ url: URL, detector: PitchVersion) {
        guard running == nil else { return }
        guard !model.isRecording, !model.isFinishing, !model.isStreaming, !model.isPreparingStream else {
            problem = "Stop recording first."
            return
        }
        problem = nil
        result = nil
        progress = 0
        status = "Opening the clip"
        running = .clip
        if url.startAccessingSecurityScopedResource() { scoped = url } // picked in Files
        model.camera.stop() // the cameras would take their share; the test while filming measures that
        model.updateIdleTimer()
        let test = ClipSpeedTest(url: url, detector: detector)
        test.decorate = SpeedTestRunner.battery
        test.field = .standard // the new system alone, whichever director is chosen for games
        clip = test
        Task.detached(priority: .userInitiated) { [weak self] in
            let outcome: Result<SpeedResult, Error>
            do {
                outcome = .success(try await test.run { fraction, what in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.clip === test else { return }
                        self.progress = fraction
                        self.status = what
                    }
                })
            } catch { outcome = .failure(error) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.clip === test else { return } // cancelled: already tidied up
                self.endClip()
                switch outcome {
                case .success(let r):
                    self.result = r
                    self.save(r, to: self.newFile("clip", detector))
                case .failure(let error): self.problem = error.localizedDescription
                }
            }
        }
    }

    func cancelClip(why: String? = nil) {
        guard let clip else { return }
        clip.cancel()
        endClip()
        problem = why
    }

    private func endClip() {
        clip = nil
        running = nil
        scoped?.stopAccessingSecurityScopedResource()
        scoped = nil
        model.camera.start()
        model.updateIdleTimer()
    }

    // MARK: - While filming

    /// Starts recording too if it isn't running. `minutes` nil = until stopped. With a `clip`, the detector watches
    /// that, played at normal speed, instead of the camera's picture; the cameras film all the same.
    /// `detector` nil: only films.
    func startFilming(_ detector: PitchVersion?, minutes: Double?, clip: URL? = nil) {
        guard running == nil else { return }
        problem = nil
        result = nil
        let test: LivePitches
        // On a clip: the new system alone, and nothing looks at what the cameras film. On the camera's picture: with the director chosen for games.
        do { test = try LivePitches(detector: detector, clip: clip?.lastPathComponent, analyses: clip != nil || !model.analysesPicture, onField: clip != nil || model.settings.cutByPitch) } catch {
            problem = error.localizedDescription
            return
        }
        startedRecording = false
        if !model.isRecording {
            model.startRecording()
            guard model.isRecording else {
                problem = "Recording couldn't start, so there's nothing to test."
                return
            }
            startedRecording = true
        }
        let now = SpeedMachine.now
        var s = ClipSpeedTest.Sampler(began: now)
        var r = SpeedResult(kind: "filming", detector: detector)
        r.samples.append(s.sample(decorate))
        live = test
        liveResult = r
        sampler = s
        until = minutes.map { now + $0 * 60 }
        lastDrops = DropCounter.shared.snapshot().values.reduce(0, +)
        lastWhy = DropCounter.shared.reasons
        lost = 0
        lastFrames = 0; lastPlayed = 0; memoryWarnings = 0
        lastWork = (0, 0)
        lastSaved = now
        file = newFile("filming", detector)
        progress = 0
        status = "Starting"
        running = .filming
        model.watchPitches(test)
        if let clip { play(clip, into: test) }
        model.updateIdleTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func play(_ url: URL, into test: LivePitches) {
        if url.startAccessingSecurityScopedResource() { scoped = url }
        let player = ClipPlayer(url: url, into: test)
        self.player = player
        Task.detached(priority: .userInitiated) { [weak self] in
            do { try await player.run() } catch {
                let why = error.localizedDescription
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.player === player else { return }
                    self.stopFilming(note: "Stopped early: the clip couldn't be played.")
                    self.problem = why
                }
            }
        }
    }

    func stopFilming(note: String? = nil) {
        guard running == .filming, let live else { return }
        player?.stop()
        timer?.invalidate()
        timer = nil
        model.watchPitches(nil)
        takeSample()
        live.finish() // at most a few body readings and a lesson
        update(finished: true, note: note)
        if let r = liveResult, let file {
            self.file = nil
            save(r, to: file)
        }
        self.live = nil
        player = nil
        scoped?.stopAccessingSecurityScopedResource()
        scoped = nil
        liveResult = nil
        sampler = nil
        running = nil
        if startedRecording, model.isRecording, !model.isStreaming { model.stopRecording() }
        model.updateIdleTimer()
    }

    private func tick() {
        guard running == .filming else { return }
        guard model.isRecording else { return stopFilming(note: "Recording was stopped.") }
        let now = SpeedMachine.now
        if let until, now >= until { return stopFilming() }
        takeSample()
        update(finished: false, note: nil)
        // Saved every minute, so a crash or an empty battery loses little.
        if now - lastSaved >= 60, let r = liveResult, let file {
            lastSaved = now
            try? r.write(to: file)
        }
    }

    private func decorate(_ s: inout SpeedResult.Sample) {
        Self.battery(&s)
        switch model.pressure {
        case .nominal: s.cameraHeat = 0
        case .fair: s.cameraHeat = 1
        case .serious: s.cameraHeat = 2
        default: s.cameraHeat = 3
        }
        s.cameras = model.camera.currentTiers.sorted { $0.key.rawValue > $1.key.rawValue }
            .map { "\($0.key.label) \($0.value.shortLabel)" }.joined(separator: ", ")
        s.savings = model.thermalSteps
        s.freeMB = Double(os_proc_available_memory()) / 1_048_576
    }

    private func takeSample() {
        guard let live, var s = sampler?.sample(decorate) else { return }
        s.took = sampler?.took(live.taken)
        let work = live.progress
        let due = work.due - lastWork.due
        if due > 0 { s.inTime = Double(work.done - lastWork.done) / Double(due) }
        lastWork = (work.due, work.done)
        let drops = DropCounter.shared.snapshot().values.reduce(0, +)
        let more = drops >= lastDrops ? drops - lastDrops : drops // a new recording starts counting again
        lastDrops = drops
        lost += more
        s.lost = more
        let why = DropCounter.shared.reasons
        s.lostWhy = why.reduce(into: [:]) { out, x in
            let before = lastWhy[x.key] ?? 0, n = x.value >= before ? x.value - before : x.value
            if n > 0 { out[x.key] = n }
        }
        lastWhy = why
        s.frames = work.frames - lastFrames
        lastFrames = work.frames
        s.memoryWarnings = memoryWarnings
        memoryWarnings = 0
        if let player {
            let now = player.state.video?.seconds ?? 0
            s.played = max(0, now - lastPlayed)
            lastPlayed = now
        }
        liveResult?.samples.append(s)
    }

    private func update(finished: Bool, note: String?) {
        guard let live, let sampler, var r = liveResult else { return }
        live.fill(&r)
        r.seconds = SpeedMachine.now - sampler.began
        r.framesLost = lost
        r.finished = finished
        r.note = note
        if let state = player?.state {
            r.video = state.video
            var notes = [note].compactMap { $0 }
            if state.late > 0 { notes.append(String(format: "The clip fell %.0f s behind: the phone couldn't read it fast enough.", state.late)) }
            if state.late > 10 { notes.append("That doesn't happen with the cameras' picture, so the score and the times here say little about a game.") }
            if state.restarts > 0 { notes.append("The clip stopped and was opened again \(state.restarts) times.") }
            r.note = notes.isEmpty ? nil : notes.joined(separator: " ")
        }
        liveResult = r
        result = r
        let share = r.samples.last?.inTime.map { String(format: " · %.0f%% in time", 100 * $0) } ?? ""
        let heat = SpeedResult.heatNames[SpeedMachine.heat]
        let pitches = r.detector == nil ? "" : r.pitcher.isEmpty ? " · looking for the pitcher" : " · \(r.calls.count) pitches"
        status = String(format: "%d:%02d", Int(r.seconds) / 60, Int(r.seconds) % 60) + pitches + share + " · \(heat)"
        if let until { progress = min(1, r.seconds / max(1, until - sampler.began)) }
    }

    private func save(_ r: SpeedResult, to url: URL) {
        do { try r.write(to: url) } catch { problem = "Couldn't save the result: \(error.localizedDescription)" }
        reload()
    }
}
