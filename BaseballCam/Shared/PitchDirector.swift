import Foundation

/// The director that decides once per pitch, on its own: the old one (DirectorEngine) isn't needed next to it. The pitch detector says when a
/// ball reached the plate; 2.5 s later PlayJudge says whether that led to a play. If so, the shot opens wide just after the ball got there,
/// never before: an earlier cut would give the play away. Without a pitch it stays on the zoom shot, also in the first minute or two, while
/// the detector is still looking for the pitcher.
///
/// Used like DirectorEngine. Not safe to call from two queues at once.
final class PitchDirector {
    struct Rule {
        /// The cut comes this long after the ball reached the plate. Calls are up to 0.1 s early.
        var late = 0.15
        /// The zoom shot before a pitch that ends a wide shot.
        var zoomBefore = 1.5
        /// A pitch called sooner than this into a play is a throw, not the next pitch.
        var playAtLeast = 8.0
        /// The pitcher and batter set for this long: the play is over.
        var setFor = 1.5
        /// Not from the first moments of a play: the two often still count as set while the ball is already on its way.
        var setAfter = 4.0
        var wideAtLeast = 5.0
        /// From here on a calm picture ends the play, and after `most` anything does.
        var calmAfter = 30.0, calmFor = 3.0, most = 60.0
    }

    private let judge: PlayJudge, config = DirectorConfig()
    var rule = Rule()
    private(set) var mode: DirectorMode
    private(set) var programCamera: CameraRole
    /// The shot between plays.
    private let resting: CameraRole
    /// The camera it wants, also while a person has chosen another.
    private var wanted: CameraRole
    private var frames: [FrameFeatures] = []
    private var waiting: [Double] = []               // pitches not judged yet
    private var lastCut = -Double.infinity, playAt = -Double.infinity
    private var game = GameContext(), usual = UsualMotion(), calmSince: Double?
    private(set) var lastMotionRatio = 0.0
    private(set) var lastTrace: DirectorTrace?
    /// Every pitch judged, and its chance of a play. For the lab and the log.
    private(set) var judged: [(t: Double, chance: Double)] = []
    private var said = "no pitch found yet"

    /// on: the camera that's on air now.
    init(judge: PlayJudge, resting: CameraRole = .tele, mode: DirectorMode = .auto, on camera: CameraRole? = nil) {
        self.judge = judge
        self.resting = resting
        self.mode = mode
        wanted = resting
        programCamera = camera ?? resting
    }

    private var isWide: Bool { wanted != resting }
    var state: PlayState { isWide ? .action : .resting }

    func setMode(_ m: DirectorMode, at t: Double) -> DirectorDecision? {
        mode = m
        let camera: CameraRole = m == .wide ? .wide : m == .tele ? .tele : wanted
        guard camera != programCamera else { return nil }
        programCamera = camera
        lastCut = t
        return DirectorDecision(camera: camera, hostTime: t, cutHostTime: t, reason: m == .auto ? "auto-resume" : "manual", confidence: 1, isManual: true)
    }

    /// The ball reached the plate at t.
    func pitch(at t: Double) { waiting.append(t) }

    /// What FieldSight saw in a frame, in order. More than one decision only if an old play ends where a new one begins.
    func process(_ f: FrameFeatures) -> [DirectorDecision] {
        let t = f.hostTime
        if let last = frames.last, t < last.hostTime { frames = [] }
        frames.append(f)
        if let first = frames.first, t - first.hostTime > 20 { frames.removeAll { t - $0.hostTime > 15 } }

        let now = game.update(f, config: config), cut = f.globalChange == true
        let baseline = usual.level(config)
        lastMotionRatio = f.wideMotion / baseline
        let calm = !cut && f.movers == 0 && lastMotionRatio <= config.calmMotionRatio
        if !calm { calmSince = nil } else if calmSince == nil { calmSince = t }
        if !isWide, !cut, f.movers < config.actionMovers, lastMotionRatio < config.actionMotionRatio { usual.add(f.wideMotion, at: t, config) }

        var out = decide(t, now)
        if out.isEmpty, mode == .auto, programCamera != wanted {        // it took over in the middle of something
            programCamera = wanted
            lastCut = t
            out = [DirectorDecision(camera: wanted, hostTime: t, cutHostTime: t, reason: "settings", confidence: 1, isManual: true)]
        }
        lastTrace = DirectorTrace(ratio: lastMotionRatio, baseline: baseline, motionHot: false, runnersHot: false, calm: calm, ignored: cut,
                                  playFor: isWide ? t - playAt : nil, mode: mode.rawValue, context: "by pitch: " + said)
        return out
    }

    private func decide(_ t: Double, _ now: GameContext.Reading) -> [DirectorDecision] {
        var out: [DirectorDecision] = []
        // A new pitch: the last play is over, even if nobody noticed.
        for p in waiting where isWide && p - playAt >= rule.playAtLeast {
            out += cut(to: resting, at: p - rule.zoomBefore, now: t, "deadBall:pitch", 0.9)
        }
        while let p = waiting.first, t - p >= PlayJudge.after - 1e-6 {
            waiting.removeFirst()
            guard let c = judge.chance(frames, pitch: p) else { said = "pitch not seen"; continue }
            judged.append((p, c))
            said = String(format: "pitch, %.0f%% chance of a play", c * 100)
            guard c >= judge.cut, !isWide else { continue }        // wide already: the play it's on for is still going
            playAt = p
            out += cut(to: resting.other, at: p + rule.late, now: t, "ballInPlay:pitch", c)
        }
        guard out.isEmpty, isWide, t - playAt >= rule.wideAtLeast else { return out }
        // Back to zoom once the next pitch is being set up. If that can't be told here, once it's calm.
        if now.reliable, let s = now.boxSettledFor.map({ min($0, t - playAt - rule.setAfter) }), s >= rule.setFor {
            return cut(to: resting, at: t - s + 0.5 * rule.setFor, now: t, "deadBall:set", 0.9)
        }
        if let c = calmSince, t - c >= rule.calmFor, !now.reliable || t - playAt >= rule.calmAfter {
            return cut(to: resting, at: t - 0.5 * rule.calmFor, now: t, "deadBall", 0.6)
        }
        if t - playAt >= rule.most { return cut(to: resting, at: t, now: t, "deadBall:long", 0.4) }
        return out
    }

    private func cut(to camera: CameraRole, at time: Double, now: Double, _ reason: String, _ confidence: Double) -> [DirectorDecision] {
        guard camera != wanted else { return [] }
        wanted = camera
        // On air, unless a person chose the camera.
        guard mode == .auto, camera != programCamera else { return [] }
        programCamera = camera
        // Never before the cut already there.
        let d = DirectorDecision(camera: camera, hostTime: now, cutHostTime: min(now, max(time, lastCut + 0.05)), reason: reason, confidence: confidence, isManual: false)
        lastCut = d.cutHostTime
        return [d]
    }
}

/// How much of the picture moves between plays here (trees, flags, the crowd), from the last quiet moments. As DirectorEngine's baseline.
private struct UsualMotion {
    private var samples: [(t: Double, v: Double)] = []

    mutating func add(_ v: Double, at t: Double, _ c: DirectorConfig) {
        samples.append((t, v))
        if let first = samples.first, first.t < t - c.baselineWindow { samples.removeAll { $0.t < t - c.baselineWindow } }
    }

    func level(_ c: DirectorConfig) -> Double {
        guard samples.count >= 10 else { return max(c.baselineFloor, 0.01) }
        return max(c.baselineFloor, samples.map(\.v).sorted()[Int(Double(samples.count - 1) * 0.6)])
    }
}
