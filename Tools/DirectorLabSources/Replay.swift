import CoreImage
import Foundation

/// One line of analysis.jsonl (same shape the iPhone app writes).
struct AnalysisLine: Codable {
    var t: Double
    var features: FrameFeatures
    var state: String
    var program: CameraRole
    /// What the director thought on this frame. nil in analysis.jsonl from older app versions.
    var why: DirectorTrace?
}

/// Collects director decisions into switch events exactly like the app's RecordingSession
/// (back-dated cuts, vetoes erase the previous auto switch).
struct SwitchCollector {
    let initialCamera: CameraRole
    private(set) var switches: [SwitchEvent] = []
    private(set) var vetoes: [SwitchEvent] = []

    init(initialCamera: CameraRole) { self.initialCamera = initialCamera }

    mutating func add(_ d: DirectorDecision) {
        if d.isVeto {
            if let last = switches.last, last.source == "auto", last.camera != d.camera {
                vetoes.append(switches.removeLast())
            }
            return
        }
        var event = SwitchEvent(t: max(0, d.cutHostTime), detectedAt: max(0, d.hostTime), camera: d.camera,
                                reason: d.reason, confidence: d.confidence, source: d.isManual ? "manual" : "auto")
        if let previous = switches.last, event.t <= previous.t {
            event.t = min(previous.t + 0.05, event.detectedAt)
        }
        switches.append(event)
    }

    func document(duration: Double, video: SwitchDocument.VideoInfo, files: [String: String]) -> SwitchDocument {
        SwitchDocument(createdAt: Date(), files: files, video: video, duration: duration,
                       initialCamera: initialCamera, switches: switches,
                       segments: SwitchDocument.segments(initial: initialCamera, switches: switches, duration: duration))
    }
}

struct ReplayResult {
    var document: SwitchDocument
    var analysis: [AnalysisLine]
    var vetoes: [SwitchEvent]
}

enum Replay {
    /// Runs the analyzer + director over a video, at the same analysis rate as the app.
    /// With `fakeTele`, `wide` should be read at full resolution (LabCameras.sourceWidth): the wide frame is
    /// scaled down from it and the zoom picture cut from it. `teleNominal` is the analyser's starting
    /// estimate of where the zoom picture sits (top-left origin).
    static func analyze(wide: SegmentedSource, tele: SyncedSource?, fakeTele: FakeTele? = nil, teleNominal: CGRect? = nil,
                        config: DirectorConfig, progress: (Double) -> Void) -> ReplayResult {
        let analyzer = FrameAnalyzer(config: config)
        analyzer.recordBoxes = true // for the debug overlay's runner boxes
        analyzer.teleNominal = teleNominal
        let director = DirectorEngine(config: config)
        let renderer = AnalysisRenderer()
        var collector = SwitchCollector(initialCamera: director.programCamera)
        var lines: [AnalysisLine] = []
        let interval = 1.0 / config.analysisFPS
        var lastAnalysis = -Double.infinity
        var lastT = 0.0

        while let frame = wide.next() {
            lastT = frame.t
            guard frame.t - lastAnalysis >= interval - 0.001 else { continue }
            lastAnalysis = frame.t

            autoreleasepool {
                let cameras = LabCameras.split(frame.image, fake: fakeTele)
                if let fake = cameras.tele, let pb = renderer.pixelBuffer(from: fake) {
                    analyzer.updateTeleMotion(pb, time: frame.t)
                } else if let tele, let teleImage = tele.image(at: frame.t), let pb = renderer.pixelBuffer(from: teleImage) {
                    analyzer.updateTeleMotion(pb, time: frame.t)
                }
                guard let pb = renderer.pixelBuffer(from: cameras.wide) else { return }
                let features = analyzer.analyzeWideFrame(pb, time: frame.t)
                if let d = director.process(features) { collector.add(d) }
                lines.append(AnalysisLine(t: frame.t, features: features, state: director.state.rawValue,
                                          program: director.programCamera, why: director.lastTrace))
            }
            if lines.count % 50 == 0 { progress(frame.t / max(wide.duration, 1)) }
        }

        let doc = collector.document(
            duration: lastT, // file timeline: segments run from 0 to the last frame
            video: .init(width: Int32(wide.size.width), height: Int32(wide.size.height), fps: wide.fps),
            files: ["wide": wide.url.lastPathComponent]
        )
        return ReplayResult(document: doc, analysis: lines, vetoes: collector.vetoes)
    }

    /// Re-runs only the director over saved features (no video decoding, takes seconds).
    static func retune(_ lines: [AnalysisLine], config: DirectorConfig) -> ReplayResult {
        let director = DirectorEngine(config: config)
        var collector = SwitchCollector(initialCamera: director.programCamera)
        var out: [AnalysisLine] = []
        for line in lines {
            var f = line.features
            f.hostTime = line.t // use the file timeline
            if let d = director.process(f) { collector.add(d) }
            out.append(AnalysisLine(t: line.t, features: f, state: director.state.rawValue,
                                   program: director.programCamera, why: director.lastTrace))
        }
        let duration = lines.last?.t ?? 0
        let doc = collector.document(duration: duration, video: .init(width: 0, height: 0, fps: 0), files: [:])
        return ReplayResult(document: doc, analysis: out, vetoes: collector.vetoes)
    }
}
