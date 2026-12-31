import AVFoundation
import CoreImage
import CoreML
import Foundation
import Vision

/// Measures whether pitch detection could run live on a phone. It does the detector's work (the same code as the lab's scan)
/// and throws the answers away: only the time counts. The app runs it (Settings › Speed test) and so does
/// `directorlab speedtest` on a Mac, with the same result file, so the two compare directly. See docs/SpeedTest.md.

// MARK: - What is measured

/// One kind of work.
enum SpeedStage: String, Codable, CaseIterable {
    case decode, crops, motion, ball, ballNoise, pitcher, plate, places, tiles, sound, director

    var label: String {
        switch self {
        case .decode: return "Reading the video"
        case .crops: return "Cutting out the grey crops"
        case .motion: return "Motion at mound and plate"
        case .ball: return "Ball finder 1"
        case .ballNoise: return "Ball finder 2"
        case .pitcher: return "Pitcher's body"
        case .plate: return "Bodies at the plate"
        case .places: return "Places the pitcher may be"
        case .tiles: return "People search"
        case .sound: return "Sound (per second)"
        case .director: return "Auto director (already in the app)"
        }
    }
}

/// A version of the detector, as amounts of work a second. Guesses by the detector's authors on Dec 31; any other mix can
/// be worked out from the times per step.
struct PitchLoad: Codable, Equatable, Identifiable {
    var id: String
    var label: String
    /// The ball finders and the motion, on every frame.
    var ball = true
    var sound = true
    /// Body readings a second, usually and around a delivery.
    var pitcherRate = 10.0
    var pitcherBurst = 10.0
    var plateRate = 0.0
    var plateBurst = 0.0
    /// Tiles searched for people a second (the whole picture is about 180).
    var tileRate = 10.0
    /// Other places where the pitcher may be standing, and readings a second of each.
    var places = 0
    var placeRate = 5.0
    /// A pretend delivery: this long, this often (seconds).
    var burstEvery = 20.0
    var burstLength = 3.0

    static let off = PitchLoad(id: "off", label: "Filming only", ball: false, sound: false, pitcherRate: 0, pitcherBurst: 0, tileRate: 0)
    static let light = PitchLoad(id: "light", label: "Light")
    static let middle = PitchLoad(id: "middle", label: "Middle", pitcherBurst: 30, plateBurst: 10)
    static let full = PitchLoad(id: "full", label: "Full", pitcherRate: 30, pitcherBurst: 30, plateRate: 10, plateBurst: 10,
                                tileRate: 60, places: 6)
    static let detectors = [light, middle, full]

    /// How often a stage is due at time `t`, a second. nil = not paced here.
    func rate(_ stage: SpeedStage, at t: Double) -> Double {
        let burst = t.truncatingRemainder(dividingBy: burstEvery) < burstLength
        switch stage {
        case .crops: return ball ? 1000 : 0 // every frame
        case .pitcher: return burst ? pitcherBurst : pitcherRate
        case .plate: return burst ? plateBurst : plateRate
        case .places: return Double(places) * placeRate
        case .tiles: return tileRate
        default: return 0
        }
    }

    /// How often on average, a second, for adding up times per step.
    func averageRate(_ stage: SpeedStage, fps: Double) -> Double {
        let share = burstLength / burstEvery
        switch stage {
        case .crops, .motion, .ball, .ballNoise: return ball ? fps : 0
        case .pitcher: return min(fps, pitcherBurst) * share + min(fps, pitcherRate) * (1 - share)
        case .plate: return min(fps, plateBurst) * share + min(fps, plateRate) * (1 - share)
        case .places: return Double(places) * placeRate
        case .tiles: return tileRate
        case .sound: return sound ? 1 : 0
        case .decode, .director: return 0
        }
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
    }

    var version = 1
    /// "clip" or "filming".
    var kind: String
    var date = Date()
    var machine = SpeedMachine.current
    var load: PitchLoad
    /// False until the test ended by itself or was stopped by the person; a crash leaves it false.
    var finished = false
    var note: String?
    var video: Video?
    /// Each step alone.
    var steps: [Step] = []
    /// The whole mix: wall-clock seconds, and per step.
    var seconds = 0.0
    var mix: [Step] = []
    var work: [Work] = []
    /// Milliseconds from a frame reaching the detector to the body readings on it.
    var delayMedian: Double?
    var delayP95: Double?
    var framesSeen: Int?
    var framesLost: Int?
    var samples: [Sample] = []

    /// Clip: seconds of work for 10 minutes of video, without reading the file (a camera doesn't need it) and without the director.
    var detectorPer10Min: Double? {
        guard kind == "clip", let video, video.seconds > 0, !mix.isEmpty else { return nil }
        return mix.filter { $0.stage != .decode && $0.stage != .director }.reduce(0) { $0 + $1.mean * Double($1.count) } / 1000 / video.seconds * 600
    }

    /// The same for any mix, from the times of each step alone.
    func estimatePer10Min(_ load: PitchLoad) -> Double? {
        guard !steps.isEmpty else { return nil }
        let fps = video?.fps ?? 30
        return steps.filter { $0.engine == nil }.reduce(0) { $0 + $1.mean / 1000 * load.averageRate($1.stage, fps: fps) * 600 }
    }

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
        s.append("BaseballCam speed test, \(kindText), \(load.label)")
        s.append("\(machine.model), \(machine.system), app \(machine.app)" + (machine.lowPower ? ", LOW POWER MODE" : ""))
        if !finished { s.append("Not finished.") }
        if let note { s.append(note) }
        if let v = video { s.append(String(format: "%@: %dx%d, %.0f fps, %.0f s used", v.name, v.width, v.height, v.fps, v.seconds)) }
        if let d = detectorPer10Min {
            s.append(String(format: "Detector: %.0f s of work per 10 minutes of video", d))
            if let v = video { s.append(String(format: "Everything, with the director and reading the file: %.1fx playback speed", v.seconds / max(seconds, 0.001))) }
        }
        let estimates = PitchLoad.detectors.compactMap { l in estimatePer10Min(l).map { String(format: "%@ %.0f s", l.label, $0) } }
        if !estimates.isEmpty { s.append("Added up from the steps, per 10 minutes: " + estimates.joined(separator: ", ")) }
        if !steps.isEmpty {
            s.append("Each step alone, ms (median / slow 5%):")
            for x in steps where x.engine == nil { s.append("  " + SpeedResult.line(x)) }
            // The rest of the sizes are in the file.
            for x in steps where x.crop == "436x434" || x.crop == "480x270" { s.append("  " + SpeedResult.line(x)) }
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
                s.append(String(format: "Camera frames lost: %d of %d (%.2f%%)", lost, seen + lost, 100 * Double(lost) / Double(max(1, seen + lost))))
            }
            if !mix.isEmpty {
                s.append("Each step while filming, ms (median / slow 5%):")
                for x in mix { s.append("  " + SpeedResult.line(x)) }
            }
        }
        s += heatLines
        return s.joined(separator: "\n")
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
        if let most = samples.map(\.memoryMB).max() { s.append(String(format: "Memory: up to %.0f MB", most)) }
        s.append(String(format: "Processor: %.1f cores busy on average", samples.map(\.cores).reduce(0, +) / Double(samples.count)))
        let lowered = Set(samples.flatMap { $0.savings ?? [] }).sorted()
        if !lowered.isEmpty { s.append("Lowered because of the heat: " + lowered.joined(separator: ", ")) }
        return s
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

    func add(_ stage: SpeedStage, engine: String? = nil, crop: String? = nil, _ seconds: Double) {
        lock.lock(); times[Key(stage: stage, engine: engine, crop: crop), default: []].append(Float(seconds * 1000)); lock.unlock()
    }

    @discardableResult
    func time<T>(_ stage: SpeedStage, engine: String? = nil, crop: String? = nil, _ body: () -> T) -> T {
        let from = SpeedMachine.now
        let out = body()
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

// MARK: - The work itself

/// The detector's steps on one camera's frames. Where the players stand isn't known in a test, so the crops are those of
/// a usual camera behind the backstop; Vision's time hardly depends on where they are.
/// `ball` must always be called from the same queue; so must `bodies` and `search` each (they keep their own requests).
final class PitchWorker {
    let frame: CGSize
    private let ctx = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
    private let mound = PitchWorker.moundBox(x: 0.5, feet: 0.45, height: PitchWorker.pitcherHeight)
    private let plate = CGRect(x: 0.34, y: 0.35, width: 0.32, height: 0.5)
    private static let pitcherHeight = 0.12
    private let moundGrid: Gray, plateGrid: Gray, corridor: Gray
    private let ballMin: Int, ballMax: Int
    private let bodyRequest = VNDetectHumanBodyPoseRequest()
    private let placeRequest = VNDetectHumanBodyPoseRequest()
    private let peopleRequest: VNDetectHumanRectanglesRequest = {
        let r = VNDetectHumanRectanglesRequest()
        r.upperBodyOnly = false
        // Left alone, this one mostly runs on the processor, several times slower.
        SpeedEngine.tie(r, to: "neural engine")
        return r
    }()
    private var nextPlace = 0, nextTile = 0

    /// Three sizes of tile, as in the lab's search (Tools/DirectorLabSources/Places.swift).
    private static let tiles: [CGRect] = {
        var out: [CGRect] = []
        for w in [0.5, 0.25, 0.16] {
            for x in stride(from: 0.0, through: 1 - w / 2, by: w / 2) {
                for y in stride(from: w == 0.5 ? 0.25 : 0.2, through: 1 - w / 2, by: w / 2) {
                    out.append(CGRect(x: min(x, 1 - w), y: min(y, 1 - w), width: w, height: w))
                }
            }
        }
        return out
    }()

    init(frame: CGSize) {
        self.frame = frame
        moundGrid = Gray(region: mound, frame: frame, maxWidth: 96)
        plateGrid = Gray(region: plate, frame: frame, maxWidth: 96)
        corridor = Gray(region: CGRect(x: 0.28, y: 0.29, width: 0.44, height: 0.43), frame: frame, maxWidth: 720)
        // The ball's size against the pitcher's, as in PitchScan.
        let px = PitchWorker.pitcherHeight * Double(frame.height) * Double(corridor.scale)
        ballMax = max(16, Int(pow(px * 0.12, 2)))
        ballMin = max(2, Int(0.5 * .pi / 4 * pow(px / 25, 2)))
    }

    /// As in PitchScan.moundBox.
    private static func moundBox(x: Double, feet: Double, height h: Double) -> CGRect {
        CGRect(x: x - h * 0.9, y: feet - h * 1.35, width: h * 1.8, height: h * 1.6).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    /// Every frame: the crops, the motion and both ball finders.
    func ball(_ image: CIImage, fps: Double, _ clock: SpeedClock) {
        clock.time(.crops) {
            moundGrid.read(image, ctx)
            plateGrid.read(image, ctx)
            corridor.read(image, ctx)
        }
        clock.time(.motion) { _ = moundGrid.motion(); _ = plateGrid.motion() }
        clock.time(.ball) { _ = corridor.blobs(minArea: ballMin, maxArea: ballMax) }
        clock.time(.ballNoise) { _ = corridor.quietBlobs(fps: fps, minArea: ballMin, maxArea: ballMax) }
    }

    func pitcher(_ image: CIImage, _ clock: SpeedClock) {
        clock.time(.pitcher) { _ = PitchPose.bodies(image, region: mound, frame: frame, request: bodyRequest) }
    }

    func plate(_ image: CIImage, _ clock: SpeedClock) {
        clock.time(.plate) { _ = PitchPose.bodies(image, region: plate, frame: frame, request: bodyRequest) }
    }

    /// One of the other places where the pitcher may be, taking turns.
    func place(_ image: CIImage, _ clock: SpeedClock) {
        nextPlace = (nextPlace + 1) % 6
        let box = PitchWorker.moundBox(x: 0.2 + 0.12 * Double(nextPlace), feet: 0.42, height: PitchWorker.pitcherHeight)
        clock.time(.places) { _ = PitchPose.bodies(image, region: box, frame: frame, request: placeRequest) }
    }

    /// One tile of the search for people, taking turns.
    func tile(_ image: CIImage, _ clock: SpeedClock) {
        let r = PitchWorker.tiles[nextTile % PitchWorker.tiles.count]
        nextTile += 1
        clock.time(.tiles) {
            let px = CGRect(x: r.minX * frame.width, y: (1 - r.maxY) * frame.height, width: r.width * frame.width, height: r.height * frame.height).integral
            let crop = image.cropped(to: px).transformed(by: CGAffineTransform(translationX: -px.minX, y: -px.minY))
            try? VNImageRequestHandler(ciImage: crop, orientation: .up, options: [:]).perform([peopleRequest])
        }
    }
}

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
            + all(.tiles, [(480, 270), (960, 540), (1920, 1080)]) {
                let r = VNDetectHumanRectanglesRequest()
                r.upperBodyOnly = false
                return r
            }
    }
}

/// The sound's share: 1-6 kHz loudness every 10 ms, and a 512-point spectrum of each (the lab only takes it at sharp
/// sounds, so this is an upper bound). One queue.
final class PitchSound {
    private var state = [Float](repeating: 0, count: 3)
    private var hop: [Float] = []
    private var recent = [Float](repeating: 0, count: 512)
    private var levels: [Float] = []
    private var cosines: [Float] = [], sines: [Float] = []

    init() {
        for i in 0..<256 {
            cosines.append(Float(cos(2 * Double.pi * Double(i) / 512)))
            sines.append(Float(sin(2 * Double.pi * Double(i) / 512)))
        }
    }

    /// Mono samples at 16 kHz.
    func feed(_ samples: [Float]) {
        for x in samples {
            // Two high-passes and a low-pass: 1-6 kHz at 16 kHz.
            state[0] += 0.325 * (x - state[0])
            let a = x - state[0]
            state[1] += 0.325 * (a - state[1])
            state[2] += 0.9 * (a - state[1] - state[2])
            hop.append(state[2])
            if hop.count == 160 { finishHop() }
        }
    }

    private func finishHop() {
        var sum: Float = 0
        for v in hop { sum += v * v }
        levels.append(20 * log10((sum / 160).squareRoot() + 1e-6))
        if levels.count > 1000 { levels.removeFirst(levels.count - 1000) }
        if levels.count % 25 == 0 { _ = levels.sorted() } // the background's median
        recent.removeFirst(hop.count)
        recent += hop
        hop.removeAll(keepingCapacity: true)
        _ = spectrum()
    }

    /// A plain radix-2 transform of the last 512 samples.
    private func spectrum() -> [Float] {
        var re = [Float](repeating: 0, count: 512), im = re
        var j = 0
        for i in 0..<512 {
            re[j] = recent[i]
            var m = 256
            while m >= 1, j & m != 0 { j ^= m; m >>= 1 }
            j |= m
        }
        var size = 2
        while size <= 512 {
            let half = size / 2, step = 512 / size
            for start in stride(from: 0, to: 512, by: size) {
                for k in 0..<half {
                    let c = cosines[k * step], s = -sines[k * step]
                    let a = start + k, b = a + half
                    let tr = re[b] * c - im[b] * s, ti = re[b] * s + im[b] * c
                    re[b] = re[a] - tr; im[b] = im[a] - ti
                    re[a] += tr; im[a] += ti
                }
            }
            size *= 2
        }
        return (0..<256).map { re[$0] * re[$0] + im[$0] * im[$0] }
    }
}

/// Decides, frame by frame, how much of a step is due, and counts what couldn't be done in time.
struct SpeedPace {
    private(set) var done = 0, missed = 0
    private var owed = 0.0
    private var last: Double?
    var due: Int { done + missed }

    /// `perFrame`: at most once on a frame (a body reading), not several (tiles). `free`: nothing earlier is still running.
    mutating func take(at t: Double, rate: Double, perFrame: Bool, free: Bool) -> Int {
        defer { last = t }
        guard let last, rate > 0 else { owed = 0; return 0 }
        let more = rate * max(0, min(t - last, 1))
        owed += perFrame ? min(more, 1) : more
        var n = 0
        if free {
            n = max(0, Int(owed + 0.1))
            if perFrame { n = min(n, 1) }
            owed -= Double(n)
            done += n
        }
        // Work may wait one turn (a body) or a quarter of a second (tiles); after that it's too late.
        let limit = perFrame ? 1.9 : max(1.9, rate / 4)
        if owed > limit {
            let lost = Int((owed - limit).rounded(.up))
            owed -= Double(lost)
            missed += lost
        }
        return n
    }
}

// MARK: - While filming

/// Does the detector's work on frames as they come, next to everything else the app does, without ever holding up the
/// camera: a step whose turn comes while the last one is still running waits or is missed, and that's counted.
final class LiveLoad {
    let load: PitchLoad
    let clock = SpeedClock()
    private let ballQueue = DispatchQueue(label: "baseballcam.speedtest.ball", qos: .userInitiated)
    private let bodyQueue = DispatchQueue(label: "baseballcam.speedtest.bodies", qos: .userInitiated)
    private let searchQueue = DispatchQueue(label: "baseballcam.speedtest.search", qos: .utility)
    private let soundQueue = DispatchQueue(label: "baseballcam.speedtest.sound", qos: .utility)
    private let sound = PitchSound()

    private let lock = NSLock()
    private var ballBusy = false, bodyBusy = false, searchBusy = false
    private var paces: [SpeedStage: SpeedPace] = [:]
    private var delays: [Float] = []
    private var frames = 0
    private var stopped = false

    // Only touched from the queue that calls `submit`.
    private var worker: PitchWorker?
    private var start: Double?
    private var last = 0.0
    private var fps = 30.0

    /// The detector's pictures come from a ClipPlayer, not from the cameras.
    let playsClip: Bool

    init(load: PitchLoad, playsClip: Bool = false) {
        self.load = load
        self.playsClip = playsClip
    }

    func stop() { lock.lock(); stopped = true; lock.unlock() }

    /// Counts a camera frame the detector doesn't look at: the other camera's, or any while a clip is played instead.
    func count() { lock.lock(); frames += 1; lock.unlock() }

    /// Waits for work in progress. Not from the camera's queue.
    func finish() {
        stop()
        for q in [ballQueue, bodyQueue, searchQueue, soundQueue] { q.sync {} }
    }

    /// One frame of the camera the detector watches, or of a clip played instead. Call from one queue; returns at once.
    func submit(_ buffer: CVPixelBuffer, time: Double, orientation: CGImagePropertyOrientation = .up, fromCamera: Bool = true) {
        let arrived = SpeedMachine.now
        let from = start ?? time
        start = from
        let t = time - from
        if t > last { fps += 0.05 * (min(240, 1 / (t - last)) - fps) }
        last = t
        let size = LiveLoad.image(buffer, orientation).extent.size
        if worker?.frame != size { worker = PitchWorker(frame: size) } // the first frame, or the heat lowered the resolution
        guard let worker else { return }

        lock.lock()
        if fromCamera { frames += 1 }
        guard !stopped else { lock.unlock(); return }
        func take(_ stage: SpeedStage, perFrame: Bool, free: Bool) -> Int {
            paces[stage, default: SpeedPace()].take(at: t, rate: load.rate(stage, at: t), perFrame: perFrame, free: free)
        }
        let ball = take(.crops, perFrame: true, free: !ballBusy)
        let pitcher = take(.pitcher, perFrame: true, free: !bodyBusy)
        let plate = take(.plate, perFrame: true, free: !bodyBusy)
        let places = take(.places, perFrame: false, free: !searchBusy)
        let tiles = take(.tiles, perFrame: false, free: !searchBusy)
        if ball > 0 { ballBusy = true }
        if pitcher + plate > 0 { bodyBusy = true }
        if places + tiles > 0 { searchBusy = true }
        lock.unlock()

        let clock = self.clock, fps = self.fps
        if ball > 0 {
            ballQueue.async {
                autoreleasepool { worker.ball(LiveLoad.image(buffer, orientation), fps: fps, clock) }
                self.lock.lock(); self.ballBusy = false; self.lock.unlock()
            }
        }
        if pitcher + plate > 0 {
            bodyQueue.async {
                autoreleasepool {
                    let image = LiveLoad.image(buffer, orientation)
                    if pitcher > 0 { worker.pitcher(image, clock) }
                    if plate > 0 { worker.plate(image, clock) }
                }
                self.lock.lock()
                self.bodyBusy = false
                self.delays.append(Float((SpeedMachine.now - arrived) * 1000))
                self.lock.unlock()
            }
        }
        if places + tiles > 0 {
            searchQueue.async {
                autoreleasepool {
                    let image = LiveLoad.image(buffer, orientation)
                    for _ in 0..<places { worker.place(image, clock) }
                    for _ in 0..<tiles { worker.tile(image, clock) }
                }
                self.lock.lock(); self.searchBusy = false; self.lock.unlock()
            }
        }
    }

    /// Upright, with its corner at zero.
    static func image(_ buffer: CVPixelBuffer, _ orientation: CGImagePropertyOrientation) -> CIImage {
        let image = CIImage(cvPixelBuffer: buffer)
        guard orientation != .up else { return image }
        let turned = image.oriented(orientation)
        return turned.transformed(by: CGAffineTransform(translationX: -turned.extent.minX, y: -turned.extent.minY))
    }

    /// Sound from the microphone, in whatever format it comes.
    func submitAudio(_ sample: CMSampleBuffer) {
        guard load.sound, let (mono, rate) = LiveLoad.mono(sample) else { return }
        let sound = self.sound, clock = self.clock
        soundQueue.async {
            let from = SpeedMachine.now
            let n = max(1, Int((rate / 16000).rounded()))
            sound.feed(n == 1 ? mono : stride(from: 0, to: mono.count - n + 1, by: n).map { i in mono[i..<(i + n)].reduce(0, +) / Float(n) })
            // Counted per second of sound, like in a clip.
            clock.add(.sound, (SpeedMachine.now - from) * rate / Double(max(1, mono.count)))
        }
    }

    private static func mono(_ sample: CMSampleBuffer) -> ([Float], Double)? {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let d = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              d.mFormatID == kAudioFormatLinearPCM, let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        var bytes = [UInt8](repeating: 0, count: length)
        guard length > 0, CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &bytes) == kCMBlockBufferNoErr else { return nil }
        let frames = CMSampleBufferGetNumSamples(sample)
        let interleaved = d.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        let step = interleaved ? max(1, Int(d.mChannelsPerFrame)) : 1
        let float = d.mFormatFlags & kAudioFormatFlagIsFloat != 0
        return bytes.withUnsafeBytes { raw -> ([Float], Double)? in
            if float, d.mBitsPerChannel == 32 {
                let p = raw.bindMemory(to: Float.self)
                return ((0..<frames).compactMap { $0 * step < p.count ? p[$0 * step] : nil }, d.mSampleRate)
            }
            if !float, d.mBitsPerChannel == 16 {
                let p = raw.bindMemory(to: Int16.self)
                return ((0..<frames).compactMap { $0 * step < p.count ? Float(p[$0 * step]) / 32768 : nil }, d.mSampleRate)
            }
            return nil
        }
    }

    var progress: (due: Int, done: Int, frames: Int) {
        lock.lock(); defer { lock.unlock() }
        return (paces.values.reduce(0) { $0 + $1.due }, paces.values.reduce(0) { $0 + $1.done }, frames)
    }

    /// Puts what happened so far into the result.
    func fill(_ result: inout SpeedResult) {
        lock.lock()
        let p = paces, d = delays.sorted(), n = frames
        lock.unlock()
        result.work = SpeedStage.allCases.compactMap { s in
            p[s].flatMap { $0.due > 0 ? SpeedResult.Work(stage: s, due: $0.due, done: $0.done) : nil }
        }
        result.mix = clock.steps(warmup: 3)
        result.framesSeen = n
        if !d.isEmpty {
            result.delayMedian = Double(d[d.count / 2])
            result.delayP95 = Double(d[min(d.count - 1, d.count * 95 / 100)])
        }
    }
}

// MARK: - A saved clip

/// Runs on a video as fast as the machine can: first every step alone, then a whole mix with the director.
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

    private let url: URL, load: PitchLoad, most: Double
    private let lock = NSLock()
    private var cancelled = false

    /// Battery and the like, which only the app knows.
    var decorate: ((inout SpeedResult.Sample) -> Void)?

    init(url: URL, load: PitchLoad, seconds: Double = 600) {
        self.url = url
        self.load = load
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
        guard seconds > 5 else { throw Failure.unreadable("The clip is too short: use at least 20 seconds.") }
        let fps = nominal > 0 ? Double(nominal) : 30
        var result = SpeedResult(kind: "clip", load: load)
        let began = SpeedMachine.now
        var sampler = Sampler(began: began)
        result.samples.append(sampler.sample(decorate))

        // 1. Each step alone, on 10 s from a quarter into the clip.
        progress(0, "Timing each step")
        let frames = try Reader(asset, track, transform, start: seconds > 40 ? seconds / 4 : 0, length: min(10, seconds))
        result.video = SpeedResult.Video(name: url.lastPathComponent, width: Int(frames.size.width), height: Int(frames.size.height), fps: fps, seconds: seconds)
        result.steps = try stepsAlone(frames, fps: fps) { progress(0.2 * $0, "Timing each step") }
        if let audio { try time(sound: asset, audio, length: min(60, seconds), into: &result) }
        result.samples.append(sampler.sample(decorate))

        // 2. The whole mix.
        progress(0.2, "Running \(load.label)")
        let whole = try Reader(asset, track, transform, start: 0, length: seconds)
        try mix(whole, fps: fps, seconds: seconds, result: &result, sampler: &sampler) { progress(0.2 + 0.8 * $0, "Running \(self.load.label)") }
        result.samples.append(sampler.sample(decorate))
        result.finished = true
        return result
    }

    private func stepsAlone(_ frames: Reader, fps: Double, progress: (Double) -> Void) throws -> [SpeedResult.Step] {
        let clock = SpeedClock(), worker = PitchWorker(frame: frames.size), probes = SpeedEngine.probes(frame: frames.size)
        let director = FrameAnalyzer(config: DirectorConfig())
        let total = max(1, Int(10 * fps)), every = max(1, Int((fps / 10).rounded())) // about 100 readings of each
        var n = 0
        while try autoreleasepool(invoking: { () throws -> Bool in
            if isCancelled { throw Failure.stopped }
            guard let frame = clock.time(.decode, { frames.next() }) else { return false }
            n += 1
            worker.ball(frame.image, fps: fps, clock)
            guard n % every == 0 else { return true }
            worker.pitcher(frame.image, clock)
            for p in probes where p.engine != "cpu" || n % (every * 5) == 0 { p.run(frame.image, clock) }
            worker.plate(frame.image, clock)
            worker.place(frame.image, clock)
            worker.tile(frame.image, clock)
            clock.time(.director) { _ = director.analyzeWideFrame(frame.buffer, time: frame.t) }
            progress(min(1, Double(n) / Double(total)))
            return true
        }) {}
        guard n > 0 else { throw Failure.unreadable("Couldn't read the clip's frames.") }
        return clock.steps(warmup: 3)
    }

    private func mix(_ frames: Reader, fps: Double, seconds: Double, result: inout SpeedResult, sampler: inout Sampler,
                     progress: (Double) -> Void) throws {
        let clock = SpeedClock(), worker = PitchWorker(frame: frames.size), load = self.load
        let director = FrameAnalyzer(config: DirectorConfig())
        var paces: [SpeedStage: SpeedPace] = [:]
        var lastDirector = -1.0, lastSample = SpeedMachine.now, sampledAt = 0.0, t = 0.0
        let from = SpeedMachine.now
        while try autoreleasepool(invoking: { () throws -> Bool in
            if isCancelled { throw Failure.stopped }
            guard let frame = clock.time(.decode, { frames.next() }) else { return false }
            t = frame.t
            func take(_ stage: SpeedStage, perFrame: Bool) -> Int {
                paces[stage, default: SpeedPace()].take(at: t, rate: load.rate(stage, at: t), perFrame: perFrame, free: true)
            }
            if take(.crops, perFrame: true) > 0 { worker.ball(frame.image, fps: fps, clock) }
            if take(.pitcher, perFrame: true) > 0 { worker.pitcher(frame.image, clock) }
            if take(.plate, perFrame: true) > 0 { worker.plate(frame.image, clock) }
            for _ in 0..<take(.places, perFrame: false) { worker.place(frame.image, clock) }
            for _ in 0..<take(.tiles, perFrame: false) { worker.tile(frame.image, clock) }
            if t - lastDirector >= 0.095 { // 10 a second, like the app
                lastDirector = t
                clock.time(.director) { _ = director.analyzeWideFrame(frame.buffer, time: t) }
            }
            let now = SpeedMachine.now
            if now - lastSample >= 5 {
                var s = sampler.sample(decorate)
                s.speed = (t - sampledAt) / (now - lastSample)
                result.samples.append(s)
                lastSample = now
                sampledAt = t
                progress(min(1, t / seconds))
            }
            return true
        }) {}
        result.seconds = SpeedMachine.now - from
        result.video?.seconds = min(seconds, max(t, 0.001))
        result.mix = clock.steps()
    }

    private func time(sound asset: AVAsset, _ track: AVAssetTrack, length: Double, into result: inout SpeedResult) throws {
        guard let reader = try? AVAssetReader(asset: asset) else { return }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ])
        guard reader.canAdd(output) else { return }
        reader.add(output)
        reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: length, preferredTimescale: 600))
        guard reader.startReading() else { return }
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let count = CMBlockBufferGetDataLength(block) / 4
            var part = [Float](repeating: 0, count: count)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 4, destination: &part)
            samples += part
        }
        let clock = SpeedClock(), sound = PitchSound()
        for i in stride(from: 0, to: samples.count - 15999, by: 16000) {
            clock.time(.sound) { sound.feed(Array(samples[i..<(i + 16000)])) }
        }
        result.steps += clock.steps(warmup: 1)
    }

    /// Heat, memory and processor at a moment.
    struct Sampler {
        let began: Double
        private var lastTime: Double
        private var lastCPU = SpeedMachine.cpuSeconds

        init(began: Double) { self.began = began; lastTime = began }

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

        func next() -> (t: Double, buffer: CVPixelBuffer, image: CIImage)? {
            while let sample = output.copyNextSampleBuffer() {
                guard let buffer = sample.imageBuffer else { continue }
                return (sample.presentationTimeStamp.seconds, buffer, LiveLoad.image(buffer, orientation))
            }
            return nil
        }
    }
}

/// Plays a saved clip at normal speed, over and over, into the code used while filming: the detector sees a real game
/// while the cameras do their own work.
final class ClipPlayer {
    private let url: URL, load: LiveLoad
    private let lock = NSLock()
    private var stopped = false
    private var played = 0.0, late = 0.0
    private var details: SpeedResult.Video?

    init(url: URL, into load: LiveLoad) {
        self.url = url
        self.load = load
    }

    func stop() { lock.lock(); stopped = true; lock.unlock() }
    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    /// The clip and how much was played, and the seconds the machine fell behind in reading it (0 if all is well).
    var state: (video: SpeedResult.Video?, late: Double) {
        lock.lock(); defer { lock.unlock() }
        var v = details
        v?.seconds = played
        return (v, late)
    }

    /// Until `stop`, or for `most` seconds.
    func run(most: Double = .infinity) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw ClipSpeedTest.Failure.unreadable("That file has no video.") }
        let (transform, nominal) = try await track.load(.preferredTransform, .nominalFrameRate)
        let length = try await asset.load(.duration).seconds
        var began = SpeedMachine.now, base = 0.0
        while !isStopped, base < most {
            let reader = try ClipSpeedTest.Reader(asset, track, transform, start: 0, length: length)
            set(SpeedResult.Video(name: url.lastPathComponent, width: Int(reader.size.width), height: Int(reader.size.height),
                                  fps: nominal > 0 ? Double(nominal) : 30, seconds: 0))
            var t = 0.0, any = false
            while !isStopped, let frame = autoreleasepool(invoking: { reader.next() }) {
                any = true
                t = base + frame.t
                if t >= most { return }
                let wait = began + t - SpeedMachine.now
                if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
                if wait < -0.5 { began -= wait } // too slow to play it: go on from here instead of racing to catch up
                advance(to: t, late: wait < -0.5 ? -wait : 0)
                autoreleasepool { load.submit(frame.buffer, time: t, orientation: reader.orientation, fromCamera: false) }
            }
            guard any || isStopped else { throw ClipSpeedTest.Failure.unreadable("Couldn't read the clip's frames.") }
            base = t + 1 / (nominal > 0 ? Double(nominal) : 30)
        }
    }

    // Locks can't be held across an await, so these are on their own.
    private func set(_ v: SpeedResult.Video) { lock.lock(); details = v; lock.unlock() }
    private func advance(to t: Double, late more: Double) { lock.lock(); played = t; late += more; lock.unlock() }
}
