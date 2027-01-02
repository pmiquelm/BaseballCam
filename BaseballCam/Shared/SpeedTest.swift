import AVFoundation
import CoreImage
import CoreML
import Foundation
import Vision

/// Runs the live pitch detector (PitchGame) and measures if the machine keeps up: its calls and its speed come from the same
/// run. The app does it (Settings › Speed test) and so does `directorlab speedtest` on a Mac, with the same result file,
/// so the two compare directly. See docs/SpeedTest.md.

// MARK: - What is measured

/// One kind of work.
enum SpeedStage: String, Codable, CaseIterable {
    case decode, crops, motion, ball, ballNoise, pitcher, plate, camera, sound, deciding, learning, search, choosing, people, videoCrops, video, field, director

    var label: String {
        switch self {
        case .decode: return "Reading the video"
        case .crops: return "Cutting out the grey crops"
        case .motion: return "Motion at mound and plate"
        case .ball: return "Ball finder 1"
        case .ballNoise: return "Ball finder 2"
        case .pitcher: return "Pitcher's body"
        case .plate: return "Bodies at the plate"
        case .camera: return "Has the camera moved"
        case .deciding: return "Deciding"
        case .learning: return "Learning from the game"
        case .search: return "Reading a place while looking for the pitcher"
        case .choosing: return "Choosing the pitcher's place"
        case .people: return "Looking for everybody in the picture"
        case .videoCrops: return "Video model: cutting out its pictures"
        case .video: return "Video model"
        case .sound: return "Sound (per second)"
        case .field: return "The field: motion and people"
        case .director: return "Auto director (already in the app)"
        }
    }
}

extension SpeedStage {
    /// Not what the app does anyway, nor reading a file, which a camera doesn't need.
    var isDetector: Bool { self != .decode && self != .director }
}

extension PitchVersion {
    /// How often a step is due, a second. crops: every frame.
    func rate(_ stage: SpeedStage) -> Double {
        switch stage {
        case .crops: return 1000
        case .pitcher: return poseRate
        case .plate: return watches ? 0 : 10            // PitchNet sees the plate: with it the bodies there add nothing
        case .camera: return 0.5
        case .search: return PitcherSearch.looks
        case .videoCrops: return watches ? PitchNet.rate : 0
        case .field: return FieldSight.rate
        default: return 0
        }
    }

    /// The results page's name, and what this build doesn't do yet.
    var fullName: String { "\(rawValue), live, \(PitcherSearch.name)" }
}

/// The learned models and the marks of the labelled clips: in the app's bundle, or in the repo for the lab.
enum PitchFiles {
    private static func url(_ name: String) -> URL? {
        let here = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Tools/Bench")
        return [Bundle.main.resourceURL, here].compactMap { $0?.appendingPathComponent(name) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// clip: a labelled clip's name gets the models learned without that clip.
    static func models(_ version: PitchVersion, clip: String?) throws -> PitchModels {
        guard let u = url("idea_models.json") else { throw ClipSpeedTest.Failure.unreadable("The pitch detector's models are missing.") }
        return try PitchModels(json: Data(contentsOf: u), version: version, clip: clip)
    }

    /// The video model, and how it's weighed with the other signals. As with `models`, a labelled clip gets the one that never saw it.
    static func video(clip: String?) throws -> (net: PitchNet, mix: PitchDetector.Mix) {
        let name = clip ?? "all"
        guard let w = url("video_model/\(name).f16"), let net = PitchNet(halves: try Data(contentsOf: w)), let m = url("video_model/mix.json"),
              let mix = try JSONDecoder().decode([String: PitchDetector.Mix].self, from: Data(contentsOf: m))[name]
        else { throw ClipSpeedTest.Failure.unreadable("The video model is missing.") }
        return (net, mix)
    }

    /// What tells a pitch that led to a play from one that didn't. As with `models`, a labelled clip gets the one that never saw it.
    static func plays(clip: String? = nil) throws -> PlayJudge {
        guard let u = url("play_model.json") else { throw ClipSpeedTest.Failure.unreadable("The play model is missing.") }
        return try PlayJudge(json: Data(contentsOf: u), clip: clip)
    }

    /// The marks for a video called like a labelled clip (Tke.mp4), if there are any.
    static func marks(for video: String) -> PitchMarks? {
        let name = (video as NSString).deletingPathExtension
        guard let u = url("truth/\(name).json"), let d = try? Data(contentsOf: u) else { return nil }
        return try? JSONDecoder().decode(PitchMarks.self, from: d)
    }
}

/// A clip's pitches, marked by hand (Tools/Bench/truth).
struct PitchMarks: Decodable {
    struct Pitch: Decodable { var t: Double; var kind: String?; var snapped: Bool? }
    var clip: String
    var pitches: [Pitch]?
    var pitchesComplete: Bool?

    /// The lab's rule (pitches.py): a call finds a pitch within 0.5 s of it, if made at most 2.5 s after the ball. until: the
    /// part of the clip that was played.
    func score(_ calls: [SpeedResult.Call], until: Double) -> SpeedResult.Score? {
        guard pitchesComplete == true, let all = pitches else { return nil }
        let real = all.filter { $0.kind != "warmup" && $0.t < until - 3 }, warm = all.filter { $0.kind == "warmup" }
        guard !real.isEmpty else { return nil }
        var pairs: [(d: Double, i: Int, j: Int)] = []
        for (i, p) in real.enumerated() {
            for (j, c) in calls.enumerated() where abs(c.t - p.t) <= 0.5 && c.t + c.late - p.t <= 2.5 { pairs.append((abs(c.t - p.t), i, j)) }
        }
        var found = Set<Int>(), used = Set<Int>()
        for p in pairs.sorted(by: { $0.d < $1.d }) where !found.contains(p.i) && !used.contains(p.j) { found.insert(p.i); used.insert(p.j) }
        let wrong = calls.indices.filter { j in
            !used.contains(j) && calls[j].t < until - 3 && warm.allSatisfy { abs($0.t - calls[j].t) > ($0.snapped == true ? 0.5 : 2) }
        }
        return SpeedResult.Score(pitches: real.count, found: found.count, wrong: wrong.count)
    }
}

// MARK: - The result file

struct SpeedResult: Codable {
    struct Machine: Codable {
        var model = "", system = "", app = ""
        var cores = 0
        var lowPower = false
    }

    struct Video: Codable {
        var name: String
        var width: Int, height: Int
        var fps: Double
        /// Seconds of it that were used.
        var seconds: Double
    }

    /// One step on its own, in milliseconds.
    struct Step: Codable {
        var stage: SpeedStage
        /// nil: as in the mix. Otherwise a crop of a fixed size on one part of the chip: "default" (left to
        /// Vision), "neural engine", "gpu" or "cpu".
        var engine: String?
        var crop: String?
        var count: Int
        var mean: Double, median: Double, p95: Double
    }

    /// While filming: how much of the work was done in time.
    struct Work: Codable {
        var stage: SpeedStage
        var due: Int
        var done: Int
    }

    struct Sample: Codable {
        /// Seconds since the test started.
        var t: Double
        /// 0 normal, 1 warm, 2 hot, 3 critical.
        var heat: Int
        var cameraHeat: Int?
        /// 0...1; nil on a Mac.
        var battery: Double?
        var charging: Bool?
        /// Processor cores kept busy by the app.
        var cores: Double
        var memoryMB: Double
        /// Clip: how many times faster than playback, since the last sample.
        var speed: Double?
        /// Filming: share of the work done in time since the last sample, and frames the cameras lost in it.
        var inTime: Double?
        var lost: Int?
        /// Filming: camera formats, and what the app lowered because of the heat.
        var cameras: String?
        var savings: [String]?
        /// Filming: frames the cameras delivered since the last sample, and why others were lost.
        var frames: Int?
        var lostWhy: [String: Int]?
        /// What iOS still lets the app use, and how often it asked for memory back since the last sample. nil on a Mac.
        var freeMB: Double?
        var memoryWarnings: Int?
        /// Seconds of the clip played since the last sample.
        var played: Double?
        /// What each step took since the last sample: the same work takes longer when the phone slows its chip down. nil in results of older builds.
        var took: [Took]?
    }

    struct Took: Codable, Equatable {
        var stage: SpeedStage
        var count: Int
        /// Milliseconds, all times together.
        var ms: Double
    }

    /// The detector's work in one minute of the video, or of the test. The first ones are the heaviest: it looks for the pitcher.
    struct Minute: Codable {
        /// Second it began at, and how long it was (the last one is shorter).
        var from: Double, seconds: Double
        /// Seconds of work, all steps together: more than `seconds` where steps ran side by side.
        var work: Double
        /// Filming: share of the work done in time.
        var inTime: Double?
    }

    /// A pitch the detector called.
    struct Call: Codable {
        /// Second of the clip or the test when the ball reached the plate.
        var t: Double
        /// Seconds from the ball to the call.
        var late: Double
        var score: Double
        var why: String
    }

    /// On a labelled clip.
    struct Score: Codable { var pitches: Int, found: Int, wrong: Int }

    var version = 2
    /// "clip" or "filming".
    var kind: String
    var date = Date()
    var machine = SpeedMachine.current
    /// "V4 Lite", "V4 Full", or nil: only filming.
    var detector: PitchVersion?
    /// The pitches it called: of a clip that repeats, the first time through.
    var calls: [Call] = []
    var score: Score?
    /// Where it took the pitcher to be: [second, middle, feet, height].
    var pitcher: [[Double]] = []
    /// False until the test ended by itself or was stopped by the person; a crash leaves it false.
    var finished = false
    var note: String?
    var video: Video?
    /// Vision on crops of fixed sizes, on each part of the chip.
    var steps: [Step] = []
    /// The detector's steps: wall-clock seconds, and per step.
    var seconds = 0.0
    var mix: [Step] = []
    var work: [Work] = []
    /// Milliseconds from a frame reaching the detector to the body readings on it.
    var delayMedian: Double?
    var delayP95: Double?
    var framesSeen: Int?
    var framesLost: Int?
    var samples: [Sample] = []
    /// nil in results of older builds.
    var minutes: [Minute]?

    /// Clip: seconds of work for 10 minutes of video, without reading the file (a camera doesn't need it) and without the director.
    var detectorPer10Min: Double? {
        guard kind == "clip", let video, video.seconds > 0, !mix.isEmpty else { return nil }
        // The sound's times are for a whole second of it, however short the pieces it came in.
        func work(_ x: Step) -> Double { x.stage == .sound ? x.mean * video.seconds : x.mean * Double(x.count) }
        return mix.filter { $0.stage.isDetector }.reduce(0) { $0 + work($1) } / 1000 / video.seconds * 600
    }

    /// The minute with the most work, and the one with the least of it done in time. Too short a rest doesn't count.
    var heaviest: Minute? { minutes?.filter { $0.seconds >= 20 }.max { $0.work / $0.seconds < $1.work / $1.seconds } }
    var slowest: Minute? { minutes?.filter { $0.seconds >= 20 && $0.inTime != nil }.min { $0.inTime! < $1.inTime! } }

    /// Share of all due work done in time.
    var inTime: Double? {
        let due = work.reduce(0) { $0 + $1.due }
        return due > 0 ? Double(work.reduce(0) { $0 + $1.done }) / Double(due) : nil
    }

    static let heatNames = ["normal", "warm", "hot", "critical"]

    /// Plain text to read on the phone or paste in a chat.
    var summary: String {
        var s: [String] = []
        let kindText = kind == "clip" ? "saved clip" : video == nil ? "while filming" : "saved clip played while filming"
        s.append("BaseballCam speed test, \(kindText)")
        s.append(detector?.fullName ?? "Filming only")
        s.append("\(machine.model), \(machine.system), app \(machine.app)" + (machine.lowPower ? ", LOW POWER MODE" : ""))
        if !finished { s.append("Not finished.") }
        if let note { s.append(note) }
        if let v = video { s.append(String(format: "%@: %dx%d, %.0f fps, %.0f s used", v.name, v.width, v.height, v.fps, v.seconds)) }
        if let d = detectorPer10Min {
            s.append(String(format: "Detector: %.0f s of work per 10 minutes of video", d))
            if let v = video { s.append(String(format: "Everything, with the director and reading the file: %.1fx playback speed", v.seconds / max(seconds, 0.001))) }
        }
        s += peakLines
        if detector != nil {
            if let p = pitcher.last {
                s.append(String(format: "Pitcher found after %.0f s, at %.2f, %.2f", pitcher[0][0], p[1], p[2]) + (pitcher.count > 1 ? ", moved \(pitcher.count - 1) times" : ""))
            } else {
                s.append("The pitcher wasn't found, so nothing could be detected.")
            }
            if let x = score { s.append("Found \(x.found) of \(x.pitches) pitches, \(x.wrong) false") }
            s.append("Pitches called: \(calls.count)")
            for c in calls { s.append(String(format: "  %d:%04.1f, said %.1f s later, score %.2f", Int(c.t) / 60, c.t.truncatingRemainder(dividingBy: 60), c.late, c.score)) }
        }
        if kind == "clip", !mix.isEmpty {
            s.append("Each step, ms (median / slow 5%):")
            for x in mix { s.append("  " + SpeedResult.line(x)) }
        }
        if !steps.isEmpty {
            s.append("Vision on each part of the chip, ms (median / slow 5%):")
            for x in steps where x.crop == "436x434" || x.crop == "480x270" { s.append("  " + SpeedResult.line(x) + (guess(x).map { " (as fast as the \($0))" } ?? "")) }
        }
        if kind == "filming" {
            s.append(String(format: "Lasted %d min %d s", Int(seconds) / 60, Int(seconds) % 60))
            if let i = inTime { s.append(String(format: "Work done in time: %.1f%%", 100 * i)) }
            for w in work where w.due > 0 {
                s.append(String(format: "  %@: %.1f%% (%.1f of %.1f a second)", w.stage.label, 100 * Double(w.done) / Double(w.due),
                                Double(w.done) / max(seconds, 1), Double(w.due) / max(seconds, 1)))
            }
            if let m = delayMedian, let p = delayP95 { s.append(String(format: "Bodies read %.0f ms after the frame (slow 5%%: %.0f ms)", m, p)) }
            if let seen = framesSeen, let lost = framesLost {
                s.append(String(format: "Camera frames lost: %d of %d (%.2f%%)", lost, seen + lost, 100 * Double(lost) / Double(max(1, seen + lost))) + lostWhy)
            }
            if !mix.isEmpty {
                s.append("Each step while filming, ms (median / slow 5%):")
                for x in mix { s.append("  " + SpeedResult.line(x)) }
            }
        }
        s += heatLines
        return s.joined(separator: "\n")
    }

    private var peakLines: [String] {
        guard let minutes, minutes.count > 1 else { return [] }
        func clock(_ t: Double) -> String { String(format: "%d:%02d", Int(t) / 60, Int(t) % 60) }
        var s: [String] = []
        if let m = heaviest {
            s.append("Heaviest minute: from \(clock(m.from)), " + String(format: "%.1f s of the detector's work", m.work / m.seconds * 60))
        }
        if let m = slowest { s.append("Slowest minute: from \(clock(m.from)), " + String(format: "%.1f%% of the work done in time", 100 * m.inTime!)) }
        s.append("Work in each minute, s: " + minutes.prefix(15).map { String(format: "%.0f", $0.work) }.joined(separator: ", ") + (minutes.count > 15 ? "…" : ""))
        return s
    }

    /// The system doesn't say which part of the chip it chose. The one that takes as long as its choice did, if only one does.
    private func guess(_ x: Step) -> String? {
        guard x.engine == "default" else { return nil }
        let like = steps.filter { $0.stage == x.stage && $0.crop == x.crop && $0.engine != "default" && abs($0.median / max(x.median, 0.001) - 1) < 0.15 }
        return like.count == 1 ? like[0].engine : nil
    }

    private static func line(_ x: Step) -> String {
        let what = [x.stage.label, x.crop, x.engine].compactMap { $0 }.joined(separator: ", ")
        return String(format: "%@: %.1f / %.1f", what, x.median, x.p95)
    }

    private var heatLines: [String] {
        guard let first = samples.first, let last = samples.last else { return [] }
        var s: [String] = []
        var times = [Double](repeating: 0, count: 4)
        for (a, b) in zip(samples, samples.dropFirst()) { times[min(3, max(0, a.heat))] += b.t - a.t }
        let parts = zip(SpeedResult.heatNames, times).filter { $0.1 > 0 }.map { String(format: "%@ %.0f min", $0, $1 / 60) }
        s.append("Heat: started \(SpeedResult.heatNames[min(3, max(0, first.heat))])" + (parts.isEmpty ? "" : ", then " + parts.joined(separator: ", ")))
        if let a = first.battery, let b = last.battery {
            let charged = samples.contains { $0.charging == true }
            s.append(String(format: "Battery: %.0f%% to %.0f%%", 100 * a, 100 * b) + (charged ? " (was plugged in, so this says nothing)" : ""))
        }
        if let most = samples.map(\.memoryMB).max() {
            s.append(String(format: "Memory: up to %.0f MB", most) + (samples.compactMap(\.freeMB).min().map { String(format: ", at least %.0f MB more allowed", $0) } ?? ""))
        }
        s.append(String(format: "Processor: %.1f cores busy on average", samples.map(\.cores).reduce(0, +) / Double(samples.count)))
        return s + heatTimeline
    }

    func write(to url: URL) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try e.encode(self).write(to: url, options: .atomic)
    }

    static func read(_ url: URL) throws -> SpeedResult {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try d.decode(SpeedResult.self, from: Data(contentsOf: url))
    }
}

// MARK: - The machine

enum SpeedMachine {
    static var current: SpeedResult.Machine {
        #if os(macOS)
        let model = sysctl("hw.model") + " (" + sysctl("machdep.cpu.brand_string") + ")"
        #else
        let model = sysctl("hw.machine")
        #endif
        let info = Bundle.main.infoDictionary
        return SpeedResult.Machine(model: model, system: ProcessInfo.processInfo.operatingSystemVersionString,
                                   app: info?["CFBundleVersion"] as? String ?? "lab",
                                   cores: ProcessInfo.processInfo.activeProcessorCount, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    static func sysctl(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return "" }
        return String(cString: bytes)
    }

    static var heat: Int {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return 0
        case .fair: return 1
        case .serious: return 2
        default: return 3
        }
    }

    /// Processor seconds used by this app so far, all cores together.
    static var cpuSeconds: Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(u.ru_utime) + s(u.ru_stime)
    }

    static var memoryMB: Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let ok = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return ok == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    static var now: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
}

/// Collects how long each step took. Any thread.
final class SpeedClock {
    private struct Key: Hashable { var stage: SpeedStage; var engine: String?; var crop: String? }
    private let lock = NSLock()
    private var times: [Key: [Float]] = [:]
    private var total = 0.0
    private var sums: [SpeedStage: (count: Int, ms: Double)] = [:]

    /// What each step took so far. Without the timings of fixed sizes.
    var taken: [SpeedResult.Took] {
        lock.lock(); defer { lock.unlock() }
        return SpeedStage.allCases.compactMap { s in sums[s].map { .init(stage: s, count: $0.count, ms: $0.ms) } }
    }

    /// Seconds of the detector's work so far. Without the sound, which takes about a thousandth of a processor.
    var spent: Double { lock.lock(); defer { lock.unlock() }; return total }

    func add(_ stage: SpeedStage, engine: String? = nil, crop: String? = nil, _ seconds: Double) {
        lock.lock()
        times[Key(stage: stage, engine: engine, crop: crop), default: []].append(Float(seconds * 1000))
        if engine == nil { sums[stage, default: (0, 0)].count += 1; sums[stage]!.ms += seconds * 1000 }
        if engine == nil, stage.isDetector, stage != .sound { total += seconds }
        lock.unlock()
    }

    @discardableResult
    func time<T>(_ stage: SpeedStage, engine: String? = nil, crop: String? = nil, _ body: () throws -> T) rethrows -> T {
        let from = SpeedMachine.now
        let out = try body()
        add(stage, engine: engine, crop: crop, SpeedMachine.now - from)
        return out
    }

    /// Leaves out the first `warmup` times of each step: loading the models isn't the work.
    func steps(warmup: Int = 0) -> [SpeedResult.Step] {
        lock.lock(); let all = times; lock.unlock()
        let order = SpeedStage.allCases
        return all.compactMap { key, v -> SpeedResult.Step? in
            let used = v.count > warmup * 2 ? Array(v.dropFirst(warmup)) : v
            guard !used.isEmpty else { return nil }
            let s = used.sorted()
            return SpeedResult.Step(stage: key.stage, engine: key.engine, crop: key.crop, count: used.count,
                                    mean: Double(used.reduce(0, +)) / Double(used.count),
                                    median: Double(s[s.count / 2]), p95: Double(s[min(s.count - 1, s.count * 95 / 100)]))
        }.sorted { (order.firstIndex(of: $0.stage)!, $0.crop ?? "", $0.engine ?? "") < (order.firstIndex(of: $1.stage)!, $1.crop ?? "", $1.engine ?? "") }
    }
}

/// Splits a test into minutes.
struct SpeedMinutes {
    private(set) var all: [SpeedResult.Minute] = []
    private var from = 0.0, spent = 0.0, due = 0, done = 0

    /// True when a minute is over at second t.
    func isOver(at t: Double) -> Bool { t >= from + 60 }

    /// Closes the minute at second t. Everything counts from the start of the test.
    mutating func close(at t: Double, spent s: Double, due d: Int = 0, done n: Int = 0) {
        guard t > from else { return }
        all.append(.init(from: from, seconds: t - from, work: s - spent, inTime: d > due ? Double(n - done) / Double(d - due) : nil))
        from = t; spent = s; due = d; done = n
    }
}

// MARK: - The chip

/// Which part of the chip Vision uses.
enum SpeedEngine {
    static func names(for request: VNRequest) -> [String] {
        guard #available(iOS 17.0, macOS 14.0, *) else { return [] }
        return ((try? request.supportedComputeStageDevices[.main]) ?? []).map(name)
    }

    /// Does nothing where that part doesn't exist or can't run it.
    static func tie(_ request: VNRequest, to wanted: String) {
        guard #available(iOS 17.0, macOS 14.0, *) else { return }
        guard let device = ((try? request.supportedComputeStageDevices[.main]) ?? []).first(where: { name($0) == wanted }) else { return }
        request.setComputeDevice(device, for: .main)
    }

    @available(iOS 17.0, macOS 14.0, *)
    private static func name(_ device: MLComputeDevice) -> String {
        switch device {
        case .cpu: return "cpu"
        case .gpu: return "gpu"
        case .neuralEngine: return "neural engine"
        @unknown default: return "other"
        }
    }

    /// Vision on a crop of a fixed size from the middle of the frame. The sizes are those timed on the iMac on Dec 31.
    struct Probe {
        let stage: SpeedStage, size: CGSize, engine: String, request: VNImageBasedRequest

        func run(_ image: CIImage, _ clock: SpeedClock) {
            let e = image.extent
            let px = CGRect(x: ((e.width - size.width) / 2).rounded(), y: ((e.height - size.height) / 2).rounded(), width: size.width, height: size.height)
            let crop = image.cropped(to: px).transformed(by: CGAffineTransform(translationX: -px.minX, y: -px.minY))
            clock.time(stage, engine: engine, crop: "\(Int(size.width))x\(Int(size.height))") {
                try? VNImageRequestHandler(ciImage: crop, orientation: .up, options: [:]).perform([request])
            }
        }
    }

    static func probes(frame: CGSize) -> [Probe] {
        func all(_ stage: SpeedStage, _ sizes: [(Int, Int)], _ make: () -> VNImageBasedRequest) -> [Probe] {
            sizes.map { CGSize(width: $0.0, height: $0.1) }.filter { $0.width <= frame.width && $0.height <= frame.height }.flatMap { size in
                (["default"] + names(for: make())).map { engine -> Probe in
                    let r = make()
                    tie(r, to: engine)
                    return Probe(stage: stage, size: size, engine: engine, request: r)
                }
            }
        }
        return all(.pitcher, [(320, 160), (436, 434), (1920, 1080)]) { VNDetectHumanBodyPoseRequest() }
            + all(.people, [(480, 270), (960, 540), (1920, 1080)]) {
                let r = VNDetectHumanRectanglesRequest()
                r.upperBodyOnly = false
                return r
            }
    }
}

/// Decides, frame by frame, how much of a step is due, and counts what couldn't be done in time.
struct SpeedPace {
    private(set) var done = 0, missed = 0
    private var owed = 0.0
    private var last: Double?
    var due: Int { done + missed }

    /// True if it's to be done on this frame. `free`: nothing earlier is still running.
    mutating func take(at t: Double, rate: Double, free: Bool) -> Bool {
        defer { last = t }
        guard let last, rate > 0 else { owed = 0; return false }
        owed += min(rate * max(0, min(t - last, 3)), 1)
        let now = free && owed > 0.9
        if now { owed -= 1; done += 1 }
        // It may wait one turn; after that it's too late.
        if owed > 1.9 { owed -= 1; missed += 1 }
        return now
    }
}

// MARK: - Live

/// Runs the detector on frames as they come, next to everything else the app does, without ever holding up the camera: a
/// step whose turn comes while the last one is still running waits or is missed, and that's counted.
final class LivePitches {
    /// nil: only counts the camera's frames.
    let detector: PitchVersion?
    /// The detector's pictures and sound come from a ClipPlayer, not from the cameras.
    let playsClip: Bool
    /// It analyses the picture itself; otherwise the app hands over its own analysis of the same camera (`analysis`).
    let analyses: Bool
    /// That analysis is FieldSight's, as in the per-pitch director, and not the old director's.
    let onField: Bool
    /// The phone is hot: FieldSight looks for people less often (Plan.light).
    var slower: Bool {
        get { lock.lock(); defer { lock.unlock() }; return hot }
        set { lock.lock(); hot = newValue; lock.unlock() }
    }
    private var hot = false
    /// What FieldSight saw in each frame, by the camera's own clock. From a queue of its own. Set before the first frame.
    var onFeatures: ((FrameFeatures) -> Void)?

    /// Where the pitcher is, for tests of the lab tool. Set before the first frame.
    var told: PitchRegion?
    /// Told each new pitch at once, by the camera's own clock: when the ball reached the plate. Comes from a queue of its own. Set before
    /// the first frame.
    var onPitch: ((Double) -> Void)?

    private let clock = SpeedClock()
    private let models: PitchModels?, video: (net: PitchNet, mix: PitchDetector.Mix)?
    private let marks: PitchMarks?
    private let ballQueue = DispatchQueue(label: "baseballcam.pitches.ball", qos: .userInitiated)
    private let bodyQueue = DispatchQueue(label: "baseballcam.pitches.bodies", qos: .userInitiated)
    private let placeQueue = DispatchQueue(label: "baseballcam.pitches.places", qos: .userInitiated)
    private let watchQueue = DispatchQueue(label: "baseballcam.pitches.video", qos: .userInitiated)
    private let peopleQueue = DispatchQueue(label: "baseballcam.pitches.people", qos: .utility)
    private let crowd = PeopleSight()
    private let analysisQueue = DispatchQueue(label: "baseballcam.pitches.analysis", qos: .userInitiated)
    private let cameraQueue = DispatchQueue(label: "baseballcam.pitches.camera", qos: .utility)
    private let soundQueue = DispatchQueue(label: "baseballcam.pitches.sound", qos: .utility)
    private let decideQueue = DispatchQueue(label: "baseballcam.pitches.decide", qos: .userInitiated)

    private let lock = NSLock()
    // Under the lock. The second of the frame each queue is busy with.
    private var ballAt: Double?, bodyAt: Double?, placeAt: Double?, analysisAt: Double?, watchAt: Double?, peopleAt: Double?
    private var watching = false, deciding = false, stopped = false
    private var newest = 0.0, soundUntil = 0.0, start: Double?
    private var paces: [SpeedStage: SpeedPace] = [:]
    private var delays: [Float] = []
    private var frames = 0
    private var calls: [SpeedResult.Call] = [], pitcher: [[Double]] = []
    private var pass = 0, passLength = 0.0
    private var minutes = SpeedMinutes()                 // the first time through a clip

    // Only touched from the queue that calls `submit`.
    private var last = 0.0, fps = 30.0, decidedAt = -1.0, analysedAt = -1.0
    private var analyzer: FrameAnalyzer?, field: FieldSight?
    private let turnCtx = CIContext(options: [.cacheIntermediates: false])
    private var game: PitchGame? {
        get { lock.lock(); defer { lock.unlock() }; return lockedGame }
        set { lock.lock(); lockedGame = newValue; lock.unlock() }
    }
    private var lockedGame: PitchGame?

    /// clip: the name of the video it will be given.
    init(detector: PitchVersion?, clip: String? = nil, analyses: Bool = true, onField: Bool = false, fps: Double = 30) throws {
        self.detector = detector
        self.analyses = analyses
        self.onField = onField
        self.fps = fps
        playsClip = clip != nil
        marks = clip.flatMap { PitchFiles.marks(for: $0) }
        models = try detector.map { [marks] in try PitchFiles.models($0, clip: marks?.clip) }
        video = detector?.watches == true ? try PitchFiles.video(clip: marks?.clip) : nil
    }

    func stop() { lock.lock(); stopped = true; lock.unlock() }

    /// Counts a camera frame the detector doesn't look at: the other camera's, or any while a clip is played instead.
    func count() { lock.lock(); frames += 1; lock.unlock() }

    /// Waits for work in progress. Not from the camera's queue.
    func finish() {
        stop()
        settle()
    }

    private func settle() {
        for q in [ballQueue, bodyQueue, placeQueue, watchQueue, peopleQueue, analysisQueue, cameraQueue, soundQueue, decideQueue] { q.sync {} }
        guard let game else { return }
        lock.lock(); let t = newest; lock.unlock()
        decideQueue.sync { self.take(game.advance(t, last: true), game) }
    }

    /// Under the lock.
    private func closeMinute(_ m: inout SpeedMinutes, at t: Double) {
        m.close(at: t, spent: clock.spent, due: paces.values.reduce(0) { $0 + $1.due }, done: paces.values.reduce(0) { $0 + $1.done })
    }

    /// The clip begins again: so does the detector. Call from the queue that calls `submit`.
    func again() {
        settle()
        lock.lock()
        if pass == 0 { passLength = newest; closeMinute(&minutes, at: newest) }
        pass += 1
        lockedGame = nil; start = nil; newest = 0; soundUntil = 0
        lock.unlock()
        analyzer = nil; field = nil
        last = 0; decidedAt = -1; analysedAt = -1
    }

    /// One frame of the camera the detector watches, or of a clip played instead. Call from one queue; returns at once.
    func submit(_ buffer: CVPixelBuffer, time: Double, orientation: CGImagePropertyOrientation = .up, fromCamera: Bool = true) {
        let arrived = SpeedMachine.now
        lock.lock()
        if fromCamera { frames += 1 }
        let from = start ?? time
        start = from
        let halted = stopped
        lock.unlock()
        guard !halted, let detector, let models else { return }
        let t = time - from
        if fromCamera, t > last { fps += 0.05 * (min(240, 1 / (t - last)) - fps) }
        last = t
        let size = LivePitches.image(buffer, orientation).extent.size
        if let game, game.size != size { game.resize(size) }     // the heat lowered the resolution
        if game == nil {
            let g = PitchGame(version: detector, models: models, size: size, clock: clock, told: told)
            if let video { g.net = video.net; g.mix = video.mix }
            game = g
        }
        guard let game else { return }
        game.arrived(t, fps: fps)
        let see = game.sights(at: t), places = game.places, shift = game.shift, clock = self.clock

        lock.lock()
        newest = t
        if pass == 0, minutes.isOver(at: t) { closeMinute(&minutes, at: t) }
        func take(_ stage: SpeedStage, free: Bool) -> Bool {
            paces[stage, default: SpeedPace()].take(at: t, rate: detector.rate(stage), free: free)
        }
        let ball = !see.isEmpty && take(.crops, free: ballAt == nil), search = !places.isEmpty && take(.search, free: placeAt == nil)
        let pitcher = !see.isEmpty && take(.pitcher, free: bodyAt == nil), plate = !see.isEmpty && take(.plate, free: bodyAt == nil)
        let look = take(.camera, free: !watching)
        let everybody = peopleAt == nil && game.wantsPeople(at: t)
        if everybody { peopleAt = t }
        if game.net != nil, !see.isEmpty { _ = take(.videoCrops, free: watchAt == nil) }
        let film = watchAt == nil ? see.filter { game.watches($0, at: t) } : []
        let show = watchAt == nil ? places.filter { game.watches($0, at: t) } : []
        if !film.isEmpty || !show.isEmpty { watchAt = t }
        if ball { ballAt = t }
        if pitcher || plate { bodyAt = t }
        if look { watching = true }
        let follow = !places.isEmpty && placeAt == nil
        if follow { placeAt = t }
        let analyse = analyses && analysisAt == nil && (analysedAt < 0 || t - analysedAt >= 0.095)       // 10 a second, like the app
        if analyses, onField { _ = take(.field, free: analysisAt == nil) }
        if analyse { analysisAt = t; analysedAt = t }
        lock.unlock()

        if follow {
            placeQueue.async {
                autoreleasepool { for p in places { game.add(place: p.read(LivePitches.image(buffer, orientation), t, body: search, shift: shift, clock), from: p) } }
                self.lock.lock(); self.placeAt = nil; self.lock.unlock()
            }
        }
        if !see.isEmpty {
            if ball {
                ballQueue.async {
                    autoreleasepool { for sight in see { game.add(frame: sight.crops(LivePitches.image(buffer, orientation), t, shift: shift, clock), from: sight) } }
                    self.lock.lock(); self.ballAt = nil; self.lock.unlock()
                }
            } else {
                for sight in see { game.missed(t, from: sight) }
            }
            if pitcher || plate {
                bodyQueue.async {
                    autoreleasepool {
                        for sight in see { game.add(bodies: sight.bodies(LivePitches.image(buffer, orientation), t, pitcher: pitcher, plate: plate, shift: shift, clock), from: sight) }
                    }
                    self.lock.lock()
                    self.bodyAt = nil
                    self.delays.append(Float((SpeedMachine.now - arrived) * 1000))
                    self.lock.unlock()
                }
            }
        }
        if !film.isEmpty || !show.isEmpty {
            watchQueue.async {
                autoreleasepool {
                    for sight in film {
                        let p = clock.time(.videoCrops) { sight.watch.read(LivePitches.image(buffer, orientation), shift: shift) }
                        game.add(watched: p, at: t, from: sight)
                    }
                    for place in show {
                        let p = clock.time(.videoCrops) { place.watch.read(LivePitches.image(buffer, orientation), shift: shift) }
                        game.add(watched: p, at: t, from: place)
                    }
                }
                self.lock.lock(); self.watchAt = nil; self.lock.unlock()
            }
        }
        if everybody {
            let own = PitchPose.copy(buffer)
            peopleQueue.async {
                autoreleasepool { game.add(people: clock.time(.people) { self.crowd.read(LivePitches.image(own, orientation), frame: size) }, at: t, shift: shift) }
                self.lock.lock(); self.peopleAt = nil; self.lock.unlock()
            }
        }
        if look {
            cameraQueue.async {
                autoreleasepool { game.look(LivePitches.image(buffer, orientation)) }
                self.lock.lock(); self.watching = false; self.lock.unlock()
            }
        }
        if analyse, onField {
            let field = self.field ?? FieldSight()
            self.field = field
            analysisQueue.async {
                autoreleasepool {
                    if let upright = LivePitches.upright(buffer, orientation, self.turnCtx) {
                        field.slower = self.slower
                        field.searching = game.searching
                        let seen = clock.time(.field) { field.read(upright, time: t) }
                        if seen.looked { game.add(analysis: seen.features, at: t) }
                        if let tell = self.onFeatures {
                            var f = seen.features
                            f.hostTime = time
                            tell(f)
                        }
                    }
                }
                self.lock.lock(); self.analysisAt = nil; self.lock.unlock()
            }
        } else if analyse {
            let analyzer = self.analyzer ?? LivePitches.newAnalyzer()
            self.analyzer = analyzer
            analysisQueue.async {
                autoreleasepool {
                    if let upright = LivePitches.upright(buffer, orientation, self.turnCtx) {
                        game.add(analysis: clock.time(.director) { analyzer.analyzeWideFrame(upright, time: t) }, at: t)
                    }
                }
                self.lock.lock(); self.analysisAt = nil; self.lock.unlock()
            }
        }
        if t - decidedAt >= 0.095 { decidedAt = t; decide(game) }
    }

    private func decide(_ game: PitchGame) {
        lock.lock()
        if deciding { lock.unlock(); return }
        deciding = true
        lock.unlock()
        decideQueue.async {
            // What every queue is done with. Sound that stops coming isn't waited for.
            self.lock.lock()
            var t = self.newest
            for busy in [self.ballAt, self.bodyAt, self.placeAt, self.watchAt, self.analysisAt] { if let busy { t = min(t, busy - 0.001) } }
            // Not for the look for everybody: it counts from when it's done, at the next choice of the pitcher's place.
            if self.soundUntil > 0 { t = min(t, max(self.soundUntil, self.newest - 1)) }
            self.lock.unlock()
            self.take(game.advance(t), game)
            self.lock.lock(); self.deciding = false; self.lock.unlock()
        }
    }

    private func take(_ new: [PitchCall], _ game: PitchGame) {
        let r = game.regions.map { [$0.t, $0.region.x, $0.region.feet, $0.region.height] }
        lock.lock()
        if pass == 0 {
            calls += new.map { SpeedResult.Call(t: $0.t, late: max($0.said, newest) - $0.t, score: $0.score, why: $0.why) }
            if !r.isEmpty { pitcher = r }
        }
        let from = start ?? 0, halted = stopped
        lock.unlock()
        if let onPitch, !halted { for c in new { onPitch(from + c.t) } }
    }

    /// The app's own analysis of the camera the detector watches, with everybody's box.
    func analysis(_ f: FrameFeatures) {
        guard !analyses else { return }
        // The app's director times nothing itself. If the system runs it on a slow part of the chip, this grows a lot.
        clock.add(.director, crop: "from frame to answer", SpeedMachine.now - f.hostTime)
        lock.lock(); let from = start, game = lockedGame; lock.unlock()
        if let from, let game { game.add(analysis: f, at: f.hostTime - from) }
    }

    static func newAnalyzer() -> FrameAnalyzer {
        let a = FrameAnalyzer(config: DirectorConfig())
        a.recordBoxes = true
        #if os(macOS)
        // In the lab: Vision left to itself is up to 4 times slower in some runs. The app's own analysis stays as it is.
        for m in Mirror(reflecting: a).children { if let r = m.value as? VNRequest { SpeedEngine.tie(r, to: "neural engine") } }
        #endif
        return a
    }

    /// Upright, with its corner at zero.
    static func image(_ buffer: CVPixelBuffer, _ orientation: CGImagePropertyOrientation) -> CIImage {
        let image = CIImage(cvPixelBuffer: buffer)
        guard orientation != .up else { return image }
        let turned = image.oriented(orientation)
        return turned.transformed(by: CGAffineTransform(translationX: -turned.extent.minX, y: -turned.extent.minY))
    }

    /// The app's analysis wants its pictures upright.
    static func upright(_ buffer: CVPixelBuffer, _ orientation: CGImagePropertyOrientation, _ ctx: CIContext) -> CVPixelBuffer? {
        guard orientation != .up else { return buffer }
        let turned = image(buffer, orientation)
        var out: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(turned.extent.width), Int(turned.extent.height), kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                            [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &out)
        if let out { ctx.render(turned, to: out) }
        return out
    }

    /// Sound from the microphone, in whatever format it comes.
    func submitAudio(_ sample: CMSampleBuffer) {
        guard !playsClip, detector != nil, let (mono, rate) = LivePitches.mono(sample) else { return }
        lock.lock(); let from = start; lock.unlock()
        if let from { submit(sound: mono, rate: rate, at: sample.presentationTimeStamp.seconds - from) }
    }

    /// Mono sound that begins at second t.
    func submit(sound: [Float], rate: Double, at t: Double) {
        lock.lock(); let game = lockedGame, halted = stopped; lock.unlock()
        guard let game, !halted, !sound.isEmpty else { return }
        soundQueue.async {
            game.add(sound: sound, rate: rate, at: t)
            self.lock.lock()
            if self.lockedGame === game { self.soundUntil = max(self.soundUntil, t + Double(sound.count) / rate - 0.03) }
            self.lock.unlock()
        }
    }

    /// All channels mixed into one, from -1 to 1.
    static func mono(_ sample: CMSampleBuffer) -> ([Float], Double)? {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let d = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              d.mFormatID == kAudioFormatLinearPCM, let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        var bytes = [UInt8](repeating: 0, count: length)
        guard length > 0, CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &bytes) == kCMBlockBufferNoErr else { return nil }
        let frames = CMSampleBufferGetNumSamples(sample)
        let interleaved = d.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        let channels = interleaved ? max(1, Int(d.mChannelsPerFrame)) : 1       // apart: the first one
        let float = d.mFormatFlags & kAudioFormatFlagIsFloat != 0
        func mix(_ count: Int, _ value: (Int) -> Float) -> [Float] {
            (0..<min(frames, count / channels)).map { i in
                var s: Float = 0
                for c in 0..<channels { s += value(i * channels + c) }
                return s / Float(channels)
            }
        }
        return bytes.withUnsafeBytes { raw -> ([Float], Double)? in
            if float, d.mBitsPerChannel == 32 {
                let p = raw.bindMemory(to: Float.self)
                return (mix(p.count) { p[$0] }, d.mSampleRate)
            }
            if !float, d.mBitsPerChannel == 16 {
                let p = raw.bindMemory(to: Int16.self)
                return (mix(p.count) { Float(p[$0]) / 32768 }, d.mSampleRate)
            }
            return nil
        }
    }

    var progress: (due: Int, done: Int, frames: Int) {
        lock.lock(); defer { lock.unlock() }
        return (paces.values.reduce(0) { $0 + $1.due }, paces.values.reduce(0) { $0 + $1.done }, frames)
    }

    /// What each step took so far.
    var taken: [SpeedResult.Took] { clock.taken }

    /// What the test's badge shows.
    var callCount: Int { lock.lock(); defer { lock.unlock() }; return calls.count }

    /// Puts what happened so far into the result.
    func fill(_ result: inout SpeedResult) {
        lock.lock()
        let p = paces, d = delays.sorted(), n = frames, until = pass == 0 ? newest : passLength
        result.calls = calls
        result.pitcher = pitcher
        var m = minutes
        if pass == 0 { closeMinute(&m, at: newest) }
        result.minutes = detector == nil ? nil : m.all
        lock.unlock()
        result.work = SpeedStage.allCases.compactMap { s in
            p[s].flatMap { $0.due > 0 ? SpeedResult.Work(stage: s, due: $0.due, done: $0.done) : nil }
        }
        result.mix = clock.steps(warmup: 3)
        result.framesSeen = n
        result.score = marks?.score(result.calls, until: until)
        if !d.isEmpty {
            result.delayMedian = Double(d[d.count / 2])
            result.delayP95 = Double(d[min(d.count - 1, d.count * 95 / 100)])
        }
    }
}

// MARK: - A saved clip

/// Runs the detector on a video as fast as the machine can, missing nothing.
final class ClipSpeedTest {
    enum Failure: LocalizedError {
        case unreadable(String), stopped
        var errorDescription: String? {
            switch self {
            case .unreadable(let why): return why
            case .stopped: return "Stopped."
            }
        }
    }

    private let url: URL, detector: PitchVersion, most: Double
    private let lock = NSLock()
    private var cancelled = false

    /// Battery and the like, which only the app knows.
    var decorate: ((inout SpeedResult.Sample) -> Void)?
    /// Where the pitcher is, for tests of the lab tool.
    var told: PitchRegion?
    /// The lab keeps what was read and tries other rules on it.
    var readings: PitchReadings?
    /// The app's analysis as saved, for timings: it isn't the detector's work.
    var savedAnalysis: PitchReadings?
    /// For the lab: only every so many looks of a step; 0 is none.
    static var fewer: [SpeedStage: Int] = [:]
    /// For the lab: a second video model beside the first.
    static var second: PitchNet?
    /// For the lab: leaves out the first frames, so that every reading falls on another frame.
    static var skip = 0
    /// For the lab: from this second on the pictures are two thirds as large, as when heat lowers the camera's resolution.
    static var shrink = Double.infinity
    /// For the lab: the look for everybody is done so many seconds late, as on a slow phone.
    static var late = 0.0
    /// The people come from FieldSight, as in the per-pitch director, and not from the old director's analysis.
    var field: FieldSight.Plan?
    /// What it saw in each frame, if it read them from the video.
    private(set) var fieldSeen: [FrameFeatures] = []
    /// The video model, and what it said.
    var net: PitchNet?
    var mix = PitchDetector.Mix()
    private(set) var judged: [[Double]] = [], searchJudged: [String] = [], again: [(t: Double, why: String)] = [], shownThere: [[Double]] = []
    private(set) var curves: [(from: Double, to: Double, v: [Float])] = []

    init(url: URL, detector: PitchVersion, seconds: Double = 600) {
        self.url = url
        self.detector = detector
        most = seconds
    }

    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    private var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    /// Heavy: call off the main thread. `progress`: 0...1 and what it is doing.
    func run(progress: @escaping (Double, String) -> Void) async throws -> SpeedResult {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.unreadable("That file has no video.") }
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        let (transform, nominal) = try await track.load(.preferredTransform, .nominalFrameRate)
        let seconds = min(most, try await asset.load(.duration).seconds)
        guard seconds > 5 else { throw Failure.unreadable("The clip is too short: use at least a minute.") }
        let fps = nominal > 0 ? Double(nominal) : 30
        var result = SpeedResult(kind: "clip", detector: detector)
        let began = SpeedMachine.now
        var sampler = Sampler(began: began)
        result.samples.append(sampler.sample(decorate))

        if readings == nil { progress(0, "Timing the chip") }
        let some = try Reader(asset, track, transform, start: seconds > 40 ? seconds / 4 : 0, length: min(10, seconds))
        result.video = SpeedResult.Video(name: url.lastPathComponent, width: Int(some.size.width), height: Int(some.size.height), fps: fps, seconds: seconds)
        if readings == nil { result.steps = try chip(some, fps: fps) { progress(0.1 * $0, "Timing the chip") } }
        result.samples.append(sampler.sample(decorate))

        let what = "Running \(detector.rawValue)"
        progress(0.1, what)
        let marks = PitchFiles.marks(for: url.lastPathComponent)
        let models = try PitchFiles.models(detector, clip: marks?.clip)
        if detector.watches, net == nil { (net, mix) = try PitchFiles.video(clip: marks?.clip) }
        if let s = Self.second { net?.second = s }
        var times = readings?.times(), short: String?
        while true {
            let whole = try Reader(asset, track, transform, start: 0, length: seconds), sound = audio.flatMap { ClipSound(asset, $0) }
            if let times { whole.only(times.filter { $0 < seconds }) }
            readings?.blind = times != nil
            readings?.rewind(dropping: short)
            do {
                try detect(whole, sound, models, fps: fps, seconds: seconds, result: &result, sampler: &sampler) { progress(0.1 + 0.9 * $0, what) }
                try readings?.save()
                if times == nil { try readings?.save(times: whole.given) }
                break
            } catch let e as PitchReadings.Missing { times = nil; short = e.key }       // once more, from the video
        }
        result.score = marks?.score(result.calls, until: result.video?.seconds ?? 0)
        result.samples.append(sampler.sample(decorate))
        result.finished = true
        return result
    }

    /// Vision on fixed crops, on each part of the chip: tells machines apart whatever the detector looks like by then.
    private func chip(_ frames: Reader, fps: Double, progress: (Double) -> Void) throws -> [SpeedResult.Step] {
        let clock = SpeedClock(), probes = SpeedEngine.probes(frame: frames.size)
        let total = max(1, Int(10 * fps)), every = max(1, Int((fps / 10).rounded()))       // about 100 readings of each
        var n = 0
        while try autoreleasepool(invoking: { () throws -> Bool in
            if isCancelled { throw Failure.stopped }
            guard let frame = frames.next() else { return false }
            n += 1
            guard n % every == 0 else { return true }
            for p in probes where p.engine != "cpu" || n % (every * 5) == 0 { p.run(try frame.image(), clock) }
            progress(min(1, Double(n) / Double(total)))
            return true
        }) {}
        guard n > 0 else { throw Failure.unreadable("Couldn't read the clip's frames.") }
        return clock.steps(warmup: 3)
    }

    private func detect(_ frames: Reader, _ sound: ClipSound?, _ models: PitchModels, fps: Double, seconds: Double, result: inout SpeedResult,
                        sampler: inout Sampler, progress: (Double) -> Void) throws {
        let clock = SpeedClock(), detector = self.detector, analyzer = LivePitches.newAnalyzer(), turnCtx = CIContext(options: [.cacheIntermediates: false])
        let sight = field.map { FieldSight(plan: $0) }
        fieldSeen = []
        let game = PitchGame(version: detector, models: models, size: frames.size, clock: clock, told: told)
        game.net = net
        if net != nil { game.mix = mix }
        let crowd = PeopleSight()
        var paces: [SpeedStage: SpeedPace] = [:], calls: [PitchCall] = []
        var analysedAt = -1.0, decidedAt = -1.0, lastSample = SpeedMachine.now, sampledAt = 0.0, t = 0.0, heard = 0.0
        let from = SpeedMachine.now
        func numbers(_ key: String, _ t: Double, _ make: () throws -> [Double]) throws -> [Double] { try readings?.numbers(key, t, make) ?? make() }
        func kept(_ kind: String, _ place: String, _ from: Double, _ t: Double, _ make: () throws -> PitchFrame) throws -> PitchFrame {
            try readings?.frame(kind, place, from, t, make) ?? make()
        }
        var skipped = 0, minutes = SpeedMinutes(), seen: [SpeedStage: Int] = [:]
        var crowds: [(at: Double, t: Double, shift: (x: Double, y: Double), people: [CGRect])] = []
        while try autoreleasepool(invoking: { () throws -> Bool in
            if isCancelled { throw Failure.stopped }
            guard let frame = clock.time(.decode, { frames.next() }) else { return false }
            if skipped < Self.skip { skipped += 1; return true }
            t = frame.t
            if minutes.isOver(at: t) { minutes.close(at: t, spent: clock.spent) }
            var size = frames.size
            func picture() throws -> CIImage {
                let i = try frame.image()
                return t < Self.shrink ? i : i.transformed(by: CGAffineTransform(scaleX: size.width / frames.size.width, y: size.height / frames.size.height))
            }
            if t >= Self.shrink {
                size = CGSize(width: size.width * 2 / 3, height: size.height * 2 / 3)
                if game.size != size { game.resize(size) }
            }
            game.arrived(t, fps: fps)
            func due(_ stage: SpeedStage) -> Bool { paces[stage, default: SpeedPace()].take(at: t, rate: detector.rate(stage), free: true) }
            let shift = game.shift, ball = due(.crops), pitcher = due(.pitcher), plate = due(.plate), body = due(.search)
            var keep: [SpeedStage: Bool] = [:]
            for (s, d) in [(SpeedStage.pitcher, pitcher), (.plate, plate), (.search, body)] {
                if d { seen[s, default: -1] += 1 }
                let n = Self.fewer[s] ?? 1
                keep[s] = n > 0 && seen[s, default: 0] % n == 0
            }
            for sight in game.sights(at: t) {
                if ball { game.add(frame: try kept(readings != nil ? "sight2" : "sight", sight.region.name, sight.from, t) { sight.crops(try picture(), t, shift: shift, clock) }, from: sight) }
                if pitcher || plate {
                    // Saved readings have every look; the ones left out are dropped here.
                    let (one, two) = readings == nil ? (pitcher && keep[.pitcher]!, plate && keep[.plate]!) : (pitcher, plate)
                    var f = try kept("bodies\(Int(detector.poseRate))", sight.region.name, sight.from, t) {
                        sight.bodies(try picture(), t, pitcher: one, plate: two, shift: shift, clock)
                    }
                    if !keep[.pitcher]! { f.pitcher = nil }
                    if !plate || !keep[.plate]! { f.bodies = [] }
                    game.add(bodies: f, from: sight)
                }
            }
            if net != nil {
                for sight in game.sights(at: t) where game.watches(sight, at: t) {
                    let v = try numbers("watch-\(sight.region.name)-\(String(format: "%.2f", sight.from))", t) {
                        PitchReadings.packed(try clock.time(.videoCrops) { sight.watch.read(try picture(), shift: shift) })
                    }
                    game.add(watched: PitchReadings.unpacked(v), at: t, from: sight)
                }
            }
            if game.wantsPeople(at: t) {
                let v = try numbers("people", t) {
                    try clock.time(.people) { crowd.read(try picture(), frame: size) }.flatMap { [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)] }
                }
                crowds.append((t + Self.late, t, shift, stride(from: 0, to: v.count, by: 4).map { CGRect(x: v[$0], y: v[$0 + 1], width: v[$0 + 2], height: v[$0 + 3]) }))
            }
            while let c = crowds.first, c.at <= t { crowds.removeFirst(); game.add(people: c.people, at: c.t, shift: c.shift) }
            for p in game.places {
                var f = try kept("place", p.place.name, p.from, t) { p.read(try picture(), t, body: readings == nil ? body && keep[.search]! : body, shift: shift, clock) }
                if !keep[.search]! { f.pitcher = nil }
                game.add(place: f, from: p)
                if game.watches(p, at: t) {
                    let v = try numbers("show-\(p.region.name)-\(String(format: "%.2f", p.from))", t) { PitchReadings.packed(try clock.time(.videoCrops) { p.watch.read(try picture(), shift: shift) }) }
                    game.add(watched: PitchReadings.unpacked(v), at: t, from: p)
                }
            }
            if due(.camera) {
                let s = try numbers("camera3", t) { game.look(try picture()); return [game.shift.x, game.shift.y, Double(game.view)] }
                game.move((s[0], s[1]), view: Int(s[2]))
            }
            if t - analysedAt >= 0.095, let field, let sight {
                analysedAt = t
                // Nothing, where it didn't look for people.
                let seen = try numbers("field-\(field.name)", t) {
                    guard let upright = LivePitches.upright(try frame.buffer(), frames.orientation, turnCtx) else { return [] }
                    sight.searching = game.searching
                    let r = clock.time(.field) { sight.read(upright, time: t) }
                    fieldSeen.append(r.features)
                    return r.looked ? PitchSeen(r.features).numbers : []
                }
                if !seen.isEmpty { game.add(analysis: PitchSeen(numbers: seen), at: t) }
            } else if t - analysedAt >= 0.095 { // 10 a second, like the app
                analysedAt = t
                let seen = try savedAnalysis?.numbers("analysis", t, { throw Failure.unreadable("The analysis isn't saved for this clip.") }) ?? numbers("analysis", t) {
                    guard let upright = LivePitches.upright(try frame.buffer(), frames.orientation, turnCtx) else { return [0, 0, 0] }
                    return PitchSeen(clock.time(.director) { analyzer.analyzeWideFrame(upright, time: t) }).numbers
                }
                game.add(analysis: PitchSeen(numbers: seen), at: t)
            }
            while heard <= t, let s = sound?.next() {
                game.add(sound: s.mono, rate: s.rate, at: s.t)
                heard = s.t + Double(s.mono.count) / s.rate
            }
            if t - decidedAt >= 0.095 { decidedAt = t; calls += game.advance(t) }
            let now = SpeedMachine.now
            if now - lastSample >= 5 {
                var s = sampler.sample(decorate)
                s.speed = (t - sampledAt) / (now - lastSample)
                s.took = sampler.took(clock.taken)
                result.samples.append(s)
                lastSample = now
                sampledAt = t
                progress(min(1, t / seconds))
            }
            return true
        }) {}
        calls += game.advance(t, last: true)
        minutes.close(at: t, spent: clock.spent)
        result.minutes = minutes.all
        result.seconds = SpeedMachine.now - from
        result.video?.seconds = min(seconds, max(t, 0.001))
        result.mix = clock.steps()
        result.calls = calls.map { SpeedResult.Call(t: $0.t, late: $0.said - $0.t, score: $0.score, why: $0.why) }
        curves = game.curves
        judged = game.judged
        searchJudged = game.searchJudged
        again = game.again
        shownThere = game.shownThere
        result.pitcher = game.regions.map { [$0.t, $0.region.x, $0.region.feet, $0.region.height] }
    }

    /// Heat, memory and processor at a moment.
    struct Sampler {
        let began: Double
        private var lastTime: Double
        private var lastCPU = SpeedMachine.cpuSeconds

        private var lastTaken: [SpeedStage: SpeedResult.Took] = [:]

        init(began: Double) { self.began = began; lastTime = began }

        /// What each step took since the last time it was asked. all: since the start.
        mutating func took(_ all: [SpeedResult.Took]) -> [SpeedResult.Took] {
            defer { for x in all { lastTaken[x.stage] = x } }
            return all.map { x in .init(stage: x.stage, count: x.count - (lastTaken[x.stage]?.count ?? 0), ms: x.ms - (lastTaken[x.stage]?.ms ?? 0)) }
                .filter { $0.count > 0 }
        }

        mutating func sample(_ decorate: ((inout SpeedResult.Sample) -> Void)? = nil) -> SpeedResult.Sample {
            let now = SpeedMachine.now, cpu = SpeedMachine.cpuSeconds
            var s = SpeedResult.Sample(t: now - began, heat: SpeedMachine.heat,
                                       cores: now - lastTime > 0.5 ? (cpu - lastCPU) / (now - lastTime) : 0, memoryMB: SpeedMachine.memoryMB)
            lastTime = now
            lastCPU = cpu
            decorate?(&s)
            return s
        }
    }

    /// Frames of the clip, upright, as the lab reads them.
    fileprivate final class Reader {
        let size: CGSize
        private let reader: AVAssetReader, output: AVAssetReaderTrackOutput
        let orientation: CGImagePropertyOrientation

        init(_ asset: AVAsset, _ track: AVAssetTrack, _ transform: CGAffineTransform, start: Double, length: Double) throws {
            switch Int((atan2(transform.b, transform.a) * 180 / .pi).rounded()) {
            case 90: orientation = .right
            case -90: orientation = .left
            case 180, -180: orientation = .down
            default: orientation = .up
            }
            reader = try AVAssetReader(asset: asset)
            output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            ])
            output.alwaysCopiesSampleData = false
            reader.add(output)
            reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), duration: CMTime(seconds: length, preferredTimescale: 600))
            guard reader.startReading() else { throw Failure.unreadable("Can't read the clip: \(reader.error?.localizedDescription ?? "unknown error")") }
            let natural = track.naturalSize
            size = orientation == .left || orientation == .right ? CGSize(width: natural.height, height: natural.width) : natural
        }

        /// It stopped before the end.
        var failed: Bool { reader.status == .failed }

        /// Frames without pictures, for a run on saved readings.
        private var times: ArraySlice<Double>?
        private(set) var given: [Double] = []
        func only(_ t: [Double]) { times = t[...] }

        struct Frame {
            let t: Double, orientation: CGImagePropertyOrientation
            fileprivate let picture: CVPixelBuffer?
            func buffer() throws -> CVPixelBuffer { if let picture { return picture }; throw PitchReadings.Missing(key: nil) }
            func image() throws -> CIImage { LivePitches.image(try buffer(), orientation) }
        }

        func next() -> Frame? {
            if let t = times?.popFirst() { return Frame(t: t, orientation: orientation, picture: nil) }
            if times != nil { return nil }
            while let sample = output.copyNextSampleBuffer() {
                guard let buffer = sample.imageBuffer else { continue }
                given.append(sample.presentationTimeStamp.seconds)
                return Frame(t: given.last!, orientation: orientation, picture: buffer)
            }
            return nil
        }
    }

    /// The clip's sound, piece by piece.
    fileprivate final class ClipSound {
        private let asset: AVAsset, track: AVAssetTrack
        private var reader: AVAssetReader, output: AVAssetReaderTrackOutput
        private var end = 0.0
        /// How often it stopped before the end and was opened again.
        private(set) var restarts = 0

        init?(_ asset: AVAsset, _ track: AVAssetTrack) {
            guard let (r, o) = Self.open(asset, track, from: 0) else { return nil }
            self.asset = asset; self.track = track
            reader = r; output = o
        }

        private static func open(_ asset: AVAsset, _ track: AVAssetTrack, from: Double) -> (AVAssetReader, AVAssetReaderTrackOutput)? {
            guard let r = try? AVAssetReader(asset: asset) else { return nil }
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
            ])
            guard r.canAdd(output) else { return nil }
            r.add(output)
            if from > 0 { r.timeRange = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 48000), duration: .positiveInfinity) }
            guard r.startReading() else { return nil }
            return (r, output)
        }

        func next() -> (mono: [Float], rate: Double, t: Double)? {
            while true {
                while let sample = output.copyNextSampleBuffer() {
                    guard let (m, rate) = LivePitches.mono(sample), !m.isEmpty else { continue }
                    let t = sample.presentationTimeStamp.seconds
                    end = t + Double(m.count) / rate
                    return (m, rate, t)
                }
                // A phone that's short of something can stop a reader for good: a new one goes on from there.
                guard reader.status == .failed, restarts < 100, let (r, o) = Self.open(asset, track, from: end) else { return nil }
                reader = r; output = o
                restarts += 1
            }
        }
    }
}

/// Plays a saved clip at normal speed, over and over, into the code used while filming: the detector sees a real game
/// while the cameras do their own work.
final class ClipPlayer {
    private let url: URL, pitches: LivePitches
    private let lock = NSLock()
    private var stopped = false
    private var played = 0.0, late = 0.0, restarts = 0
    private var details: SpeedResult.Video?

    init(url: URL, into pitches: LivePitches) {
        self.url = url
        self.pitches = pitches
    }

    func stop() { lock.lock(); stopped = true; lock.unlock() }
    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    /// The clip and how much was played, and the seconds the machine fell behind in reading it (0 if all is well).
    /// restarts: how often its picture or sound stopped and was opened again.
    var state: (video: SpeedResult.Video?, late: Double, restarts: Int) {
        lock.lock(); defer { lock.unlock() }
        var v = details
        v?.seconds = played
        return (v, late, restarts)
    }

    /// Until `stop`, or for `most` seconds.
    func run(most: Double = .infinity) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw ClipSpeedTest.Failure.unreadable("That file has no video.") }
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        let (transform, nominal) = try await track.load(.preferredTransform, .nominalFrameRate)
        let length = try await asset.load(.duration).seconds
        var began = SpeedMachine.now, base = 0.0
        while !isStopped, base < most {
            var reader = try ClipSpeedTest.Reader(asset, track, transform, start: 0, length: length)
            let sound = audio.flatMap { ClipSpeedTest.ClipSound(asset, $0) }
            set(SpeedResult.Video(name: url.lastPathComponent, width: Int(reader.size.width), height: Int(reader.size.height),
                                  fps: nominal > 0 ? Double(nominal) : 30, seconds: 0))
            var t = 0.0, heard = 0.0, any = false, newest = -1.0, again = 0
            while !isStopped {
                guard let frame = autoreleasepool(invoking: { reader.next() }) else {
                    guard reader.failed, any, again < 100 else { break }
                    reader = try ClipSpeedTest.Reader(asset, track, transform, start: newest, length: length - newest)
                    again += 1
                    restarted()
                    continue
                }
                guard frame.t > newest else { continue }        // opened again: it had this one
                newest = frame.t
                any = true
                t = base + frame.t
                if t >= most { return }
                let wait = began + t - SpeedMachine.now
                if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
                if wait < -0.5 { began -= wait } // too slow to play it: go on from here instead of racing to catch up
                advance(to: t, late: wait < -0.5 ? -wait : 0)
                autoreleasepool { if let b = try? frame.buffer() { pitches.submit(b, time: frame.t, orientation: reader.orientation, fromCamera: false) } }
                let before = sound?.restarts ?? 0
                while heard <= frame.t, let s = sound?.next() {
                    pitches.submit(sound: s.mono, rate: s.rate, at: s.t)
                    heard = s.t + Double(s.mono.count) / s.rate
                }
                if (sound?.restarts ?? 0) > before { restarted() }
            }
            guard any || isStopped else { throw ClipSpeedTest.Failure.unreadable("Couldn't read the clip's frames.") }
            base = t + 1 / (nominal > 0 ? Double(nominal) : 30)
            if !isStopped, base < most { pitches.again() }
        }
    }

    // Locks can't be held across an await, so these are on their own.
    private func set(_ v: SpeedResult.Video) { lock.lock(); details = v; lock.unlock() }
    private func restarted() { lock.lock(); restarts += 1; lock.unlock() }
    private func advance(to t: Double, late more: Double) { lock.lock(); played = t; late += more; lock.unlock() }
}
