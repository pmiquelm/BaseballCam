import Foundation

/// The director that decides once per pitch. The pitch detector says when a ball reached the plate; 2.5 s later PlayJudge says
/// whether that led to a play. If so, the shot opens wide just after the ball got there, never before: an earlier cut would give
/// the play away. Without a pitch it stays on the zoom shot.
///
/// Today's director (DirectorEngine) keeps cutting until the first pitch has been called, since the detector needs a minute or
/// two to find the pitcher, and again if no pitch was called for a long time: something may be wrong then.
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
        /// Without a call for so long, today's director takes over.
        var silence = 360.0
    }

    private let engine: DirectorEngine, judge: PlayJudge
    var rule = Rule()
    private(set) var mode: DirectorMode = .auto
    private(set) var programCamera: CameraRole
    /// The camera it wants, also while a person has chosen another.
    private var wanted: CameraRole
    private var frames: [FrameFeatures] = []
    private var waiting: [Double] = []               // pitches not judged yet
    private var lastCall = -Double.infinity
    private var lastCut = -Double.infinity, playAt = -Double.infinity
    /// Today's director opened the wide shot that's on: it also says when it's over.
    private var engineOpened = false
    private var game = GameContext(), calmSince: Double?
    /// Every pitch judged, and its chance of a play. For the lab and the log.
    private(set) var judged: [(t: Double, chance: Double)] = []
    private var said: String?

    /// engine: today's director. It's only used in auto mode from here on.
    init(engine: DirectorEngine, judge: PlayJudge) {
        self.engine = engine
        self.judge = judge
        programCamera = engine.programCamera
        mode = engine.mode
        _ = engine.setMode(.auto, at: 0)
        wanted = engine.programCamera
    }

    private var resting: CameraRole { engine.config.restingCamera }
    private var isWide: Bool { wanted != resting }
    var state: PlayState { isWide ? .action : .resting }
    var lastMotionRatio: Double { engine.lastMotionRatio }
    /// True while pitches decide.
    private(set) var byPitch = false

    var lastTrace: DirectorTrace? {
        guard byPitch, var t = engine.lastTrace else { return engine.lastTrace }
        t.hotFor = nil; t.calmFor = nil; t.vetoLeft = nil; t.blocker = nil
        t.playFor = isWide ? frames.last.map { $0.hostTime - playAt } : nil
        t.mode = mode.rawValue
        t.context = said.map { "by pitch: " + $0 } ?? "by pitch"
        return t
    }

    func setMode(_ m: DirectorMode, at t: Double) -> DirectorDecision? {
        mode = m
        let camera: CameraRole = m == .wide ? .wide : m == .tele ? .tele : wanted
        guard camera != programCamera else { return nil }
        programCamera = camera
        lastCut = t
        return DirectorDecision(camera: camera, hostTime: t, cutHostTime: t, reason: m == .auto ? "auto-resume" : "manual", confidence: 1, isManual: true)
    }

    /// The ball reached the plate at t.
    func pitch(at t: Double) {
        lastCall = max(lastCall, t)
        waiting.append(t)
    }

    /// One analysed frame, in order. More than one decision only if an old play ends where a new one begins.
    func process(_ f: FrameFeatures) -> [DirectorDecision] {
        let t = f.hostTime
        if let last = frames.last, t < last.hostTime { frames = [] }
        frames.append(f)
        if let first = frames.first, t - first.hostTime > 20 { frames.removeAll { t - $0.hostTime > 15 } }

        let old = engine.process(f)
        let now = game.update(f, config: engine.config)
        let calm = f.globalChange != true && f.movers == 0 && engine.lastMotionRatio <= engine.config.calmMotionRatio
        if !calm { calmSince = nil } else if calmSince == nil { calmSince = t }

        let was = byPitch
        byPitch = t - lastCall <= rule.silence
        guard byPitch else {
            waiting = []
            guard let old else {
                // The old director may have gone its own way in the meantime: join it when it's at rest.
                return was && isWide && engine.state == .resting ? cut(to: resting, at: t, now: t, "takeover", 0.5) : []
            }
            if old.camera == wanted { return [] }
            wanted = old.camera
            engineOpened = isWide
            if isWide { playAt = old.cutHostTime }
            return show(old)
        }

        var out: [DirectorDecision] = []
        if engineOpened, isWide, let old, old.camera == resting {
            wanted = resting
            out += show(old)
        }
        // A new pitch: the last play is over, even if nobody noticed.
        for p in waiting where isWide && p - playAt >= rule.playAtLeast {
            out += cut(to: resting, at: p - rule.zoomBefore, now: t, "deadBall:pitch", 0.9)
        }
        while let p = waiting.first, t - p >= PlayJudge.after - 1e-6 {
            waiting.removeFirst()
            guard let c = judge.chance(frames, pitch: p) else { said = "pitch not seen"; continue }
            judged.append((p, c))
            said = String(format: "pitch, %.0f%% chance of a play", c * 100)
            guard c >= judge.cut else { continue }
            if isWide {                              // the play it's on for is still going
                if engineOpened { engineOpened = false; playAt = p }
                continue
            }
            playAt = p
            engineOpened = false
            out += cut(to: resting.other, at: p + rule.late, now: t, "ballInPlay:pitch", c)
        }
        guard out.isEmpty, isWide, !engineOpened || t - playAt >= rule.most, t - playAt >= rule.wideAtLeast else { return out }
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
        return show(DirectorDecision(camera: camera, hostTime: now, cutHostTime: time, reason: reason, confidence: confidence, isManual: false))
    }

    /// Puts it on air, unless a person chose the camera.
    private func show(_ d: DirectorDecision) -> [DirectorDecision] {
        guard mode == .auto, d.camera != programCamera else { return [] }
        var d = d
        if !d.isVeto {
            // Never before the cut already there.
            d = DirectorDecision(camera: d.camera, hostTime: d.hostTime, cutHostTime: min(d.hostTime, max(d.cutHostTime, lastCut + 0.05)),
                                 reason: d.reason, confidence: d.confidence, isManual: false)
            lastCut = d.cutHostTime
        }
        programCamera = d.camera
        return [d]
    }
}
