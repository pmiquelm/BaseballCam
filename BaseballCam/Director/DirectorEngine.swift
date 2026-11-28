import Foundation

/// Tunable parameters for the automatic director. Defaults are a starting point —
/// record a game, then tune them against analysis.jsonl.
struct DirectorConfig: Codable, Equatable {
    /// How many wide frames per second are analysed with Vision.
    var analysisFPS: Double = 10
    /// Top fraction of the wide frame ignored (sky, stands, netting).
    var ignoreTopFraction: Double = 0.2

    /// Rolling window (seconds) for the "calm" motion baseline.
    var baselineWindow: Double = 45
    /// Lower bound on the baseline so a perfectly still scene doesn't make everything look "hot".
    var baselineFloor: Double = 0.004

    /// Wide motion must exceed baseline × this to count as action.
    var actionMotionRatio: Double = 2.5
    /// …and at least this fraction of the frame must be changing.
    var actionActiveFraction: Double = 0.03
    /// A person moving faster than this counts as running, in body heights per second (their own
    /// box height), so it means the same near the plate and in the outfield. Walking ≈ 0.8,
    /// jogging ≈ 1.7, sprinting ≈ 4.5.
    var runnerSpeed: Double = 1.5
    /// This many runners alone triggers "ball in play".
    var actionMovers: Int = 2
    /// Action must persist this long before switching to wide.
    var triggerHold: Double = 0.5
    /// A gap this long (seconds) in a trigger or calm streak doesn't restart it, e.g. Vision
    /// losing a runner for a frame. The streak must still be "on" for most of its frames.
    var dropoutTolerance: Double = 0.3

    /// Motion below baseline × this (and no runners) counts as calm.
    var calmMotionRatio: Double = 1.5
    /// Calm must persist this long before returning to the zoom shot.
    var settleHold: Double = 3.0
    /// Stay on wide at least this long once a play starts.
    var minWideDuration: Double = 5.0
    /// Never cut faster than this between any two shots.
    var minShotDuration: Double = 2.0

    /// How far before the detected onset the recorded edit should cut to wide.
    var cutLeadTime: Double = 0.3

    /// Hindsight veto: if a "ball in play" fizzles out within this many seconds of the switch
    /// (catcher's throw back, pickoff move, a coach walking out), the switch is erased as if it
    /// never happened. Invisible on a delayed stream and in the recorded edit. 0 = off.
    var vetoWindow: Double = 1.5
    /// How long it must stay calm inside the veto window to veto.
    var vetoCalmHold: Double = 0.5

    /// When more than this fraction of the frame changes at once, it's the camera (shake,
    /// exposure or focus jump), not a play. Such frames are ignored. 1 = off.
    var globalChangeFraction: Double = 0.5

    /// Work out who is who (pitcher, catcher, umpire, batter, runners) from position and body pose.
    /// Logged with every frame; adds Vision's body-pose request to the analysis.
    var identifyRoles: Bool = true

    /// Person detections below this confidence are dropped. Partly hidden people (the catcher behind
    /// the umpire) come back from Vision at low confidence.
    var personMinConfidence: Double = 0.3

    /// Run person detection on two overlapping halves of the frame instead of the whole 16:9 frame.
    /// Vision shrinks its input, and on the whole frame it often finds nobody at all; on halves it finds
    /// the plate group and it's cheaper too.
    var personTiles: Bool = true

    /// Once home plate is learned, also detect people on a crop around the plate (batter, catcher,
    /// umpire; body pose runs there too) and one around the mound (the pitcher).
    var plateZoom: Bool = true
    /// Also detect people in the zoom camera's picture (sharper and bigger there), placed in the wide frame;
    /// the plate and mound crops are skipped while the zoom picture covers them.
    var teleDetect: Bool = true
    /// Detect on the two halves of the wide frame only every this many analysed frames (1 = every frame).
    /// The tracker carries people through the frames in between; the plate, mound and zoom picture still
    /// run every frame.
    var wideTileEvery: Int = 1

    /// Use the player roles to direct (see GameContext): the batter running starts a play, motion away
    /// from a pitch needs stronger evidence, and the pitcher and batter set again ends a play. Falls
    /// back to motion and runners alone whenever the roles aren't reliable.
    var useRoles: Bool = true
    /// A ball in play can only follow a pitch: one seen set up (pitcher on the mound, batter at the
    /// plate) within this many seconds.
    var pitchContextWindow: Double = 12
    /// With no pitch set up recently (mound visit, pitching change, between innings, warm-ups), motion
    /// and runners must be this many times stronger to count as a play.
    var offPitchFactor: Double = 2
    /// The roles count as reliable while the full set-up has been seen within this many seconds.
    var contextReliableWindow: Double = 150
    /// The batter running this long right after a pitch starts a play.
    var batterRunHold: Double = 0.3
    /// The pitcher sprinting off the mound for `pitcherRunHold` seconds right after a pitch (fielding a bunt
    /// or comebacker, covering first) starts a play, even with the batter hidden.
    var pitcherFielding: Bool = true
    var pitcherRunHold: Double = 0.5
    /// After a play, the pitcher and batter set and still for this long ends it (even with fielders
    /// still jogging back).
    var setReturnHold: Double = 1.5
    /// With the roles reliable, a play only ends when the next pitch is being set up (pitcher on the mound,
    /// batter in the box, umpire behind the plate, all still), not when the picture calms down: a runner lost
    /// by the detector, or fielders holding the ball, look calm while the play is still on.
    var returnNeedsSet: Bool = true
    /// Plays are rarely longer than this (seconds): after it, the play ends on calm as usual, set-up or not
    /// (an inning change, a timeout, umpires talking, warm-up throws with nobody batting).
    var setReturnFallback: Double = 30
    /// The umpire must be found behind the plate too before a play ends.
    var returnNeedsUmpire: Bool = true
    /// Someone this many times taller than a batter at the plate is right in front of the camera (nearer
    /// than the umpire), not a player: they don't count as running.
    var nearCameraFactor: Double = 3
    /// Hindsight veto using the roles: a motion trigger right after a pitch, with the pitcher and batter
    /// still set and nobody running, was the pitch and swing, not a ball in play.
    var roleVeto: Bool = true

    /// The shot used between plays (pitcher/batter).
    var restingCamera: CameraRole = .tele

    /// Minimum share of frames in a streak that must be "on" (the rest are tolerated dropouts).
    static let streakMinFraction = 0.6
}

extension DirectorConfig {
    /// Tolerant decoding: a missing or unknown field keeps its default, so settings saved by an
    /// older version (and old `director.json` files) still load.
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func load<T: Decodable>(_ key: CodingKeys, _ value: inout T) {
            if let v = (try? c.decodeIfPresent(T.self, forKey: key)) ?? nil { value = v }
        }
        load(.analysisFPS, &analysisFPS)
        load(.ignoreTopFraction, &ignoreTopFraction)
        load(.baselineWindow, &baselineWindow)
        load(.baselineFloor, &baselineFloor)
        load(.actionMotionRatio, &actionMotionRatio)
        load(.actionActiveFraction, &actionActiveFraction)
        load(.runnerSpeed, &runnerSpeed)
        load(.actionMovers, &actionMovers)
        load(.triggerHold, &triggerHold)
        load(.dropoutTolerance, &dropoutTolerance)
        load(.calmMotionRatio, &calmMotionRatio)
        load(.settleHold, &settleHold)
        load(.minWideDuration, &minWideDuration)
        load(.minShotDuration, &minShotDuration)
        load(.cutLeadTime, &cutLeadTime)
        load(.vetoWindow, &vetoWindow)
        load(.vetoCalmHold, &vetoCalmHold)
        load(.globalChangeFraction, &globalChangeFraction)
        load(.identifyRoles, &identifyRoles)
        load(.personMinConfidence, &personMinConfidence)
        load(.personTiles, &personTiles)
        load(.plateZoom, &plateZoom)
        load(.teleDetect, &teleDetect)
        load(.wideTileEvery, &wideTileEvery)
        load(.useRoles, &useRoles)
        load(.pitchContextWindow, &pitchContextWindow)
        load(.offPitchFactor, &offPitchFactor)
        load(.contextReliableWindow, &contextReliableWindow)
        load(.batterRunHold, &batterRunHold)
        load(.pitcherFielding, &pitcherFielding)
        load(.pitcherRunHold, &pitcherRunHold)
        load(.setReturnHold, &setReturnHold)
        load(.returnNeedsSet, &returnNeedsSet)
        load(.setReturnFallback, &setReturnFallback)
        load(.returnNeedsUmpire, &returnNeedsUmpire)
        load(.nearCameraFactor, &nearCameraFactor)
        load(.roleVeto, &roleVeto)
        load(.restingCamera, &restingCamera)
    }
}

enum DirectorMode: String, CaseIterable, Identifiable {
    case auto
    case wide
    case tele

    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "Auto"
        case .wide: return "Wide"
        case .tele: return "Zoom"
        }
    }
}

enum PlayState: String {
    /// Between pitches / before the pitch: zoom on pitcher and batter.
    case resting
    /// Ball in play: wide.
    case action
}

struct DirectorDecision {
    let camera: CameraRole
    /// Host time the decision was made (when the live stream switched).
    let hostTime: Double
    /// Host time the recorded edit should cut (back-dated to the action onset).
    let cutHostTime: Double
    let reason: String
    let confidence: Double
    let isManual: Bool
    /// True when this decision cancels the previous auto switch. `cutHostTime` is then the
    /// vetoed cut's time, so a delayed stream / the edit simply never cuts.
    var isVeto: Bool = false
}

/// What the director saw and thought on one frame. Logged by DirectorLab so its overlay can
/// say exactly why each camera is on air.
struct DirectorTrace: Codable {
    /// Wide motion ÷ calm baseline.
    var ratio: Double
    var baseline: Double
    /// Motion is above the trigger (ratio and moving area).
    var motionHot: Bool
    /// Enough people running.
    var runnersHot: Bool
    /// Calm: motion low and nobody running.
    var calm: Bool
    /// Frame ignored: the whole picture changed (camera shake, exposure or focus jump).
    var ignored: Bool
    /// How long the ball-in-play trigger has held (resting only).
    var hotFor: Double?
    /// How long it has been calm (action only).
    var calmFor: Double?
    /// How long the current play has lasted on wide (action only).
    var playFor: Double?
    /// Seconds left in which a fizzling play would still be vetoed.
    var vetoLeft: Double?
    /// A switch is due but held back, and why.
    var blocker: String?
    /// Director mode ("auto", "wide", "tele").
    var mode: String
    /// What the player roles say (GameContext), in words; nil when roles aren't used.
    var context: String? = nil
    /// The roles are reliable and a pitch was set up recently: normal evidence is enough for a play.
    var pitchLikely: Bool? = nil
    /// The batter has been running this long (seconds).
    var batterRunningFor: Double? = nil
    /// The pitcher has been sprinting off the mound this long (seconds).
    var pitcherRunningFor: Double? = nil
}

/// State machine that turns per-frame features into camera switches.
///
///   resting (zoom) --[batter running after a pitch, sustained motion burst or ≥2 runners]--> action (wide)
///   action (wide)  --[calm for settleHold, or pitcher and batter set again; after minWideDuration]--> resting (zoom)
///
/// The motion baseline is learned continuously from resting periods only, so it
/// adapts to wind in the trees, flags, crowd movement etc. With reliable player roles (GameContext),
/// motion and runners need `offPitchFactor`× the evidence when no pitch has been set up recently.
final class DirectorEngine {
    var config: DirectorConfig {
        didSet { if config.restingCamera != oldValue.restingCamera, state == .resting, mode == .auto { pendingCamera = config.restingCamera } }
    }

    private(set) var state: PlayState = .resting
    private(set) var programCamera: CameraRole
    private(set) var mode: DirectorMode = .auto

    private var baselineSamples: [(t: Double, v: Double)] = []
    private var hot = Streak()
    private var calm = Streak()
    private var lastSwitch: Double = -.infinity
    private var actionStartedAt: Double = 0
    private var actionDetectedAt: Double = 0
    private var actionReason = ""
    private var actionCutAt: Double = 0
    private var actionCutEmitted = false
    private var lastSwitchBeforeAction: Double = -.infinity
    private var vetoCalmSince: Double?
    private var pendingCamera: CameraRole?
    private var context = GameContext()

    /// Latest score for the HUD: motion / baseline.
    private(set) var lastMotionRatio: Double = 0
    private(set) var lastBaseline: Double = 0
    /// Why the director did what it did on the last processed frame.
    private(set) var lastTrace: DirectorTrace?

    init(config: DirectorConfig) {
        self.config = config
        self.programCamera = config.restingCamera
    }

    var actionCamera: CameraRole { config.restingCamera.other }

    /// Manual override. Returns a decision if the program camera changes.
    func setMode(_ newMode: DirectorMode, at time: Double) -> DirectorDecision? {
        mode = newMode
        switch newMode {
        case .auto:
            hot.reset()
            calm.reset()
            let target = state == .action ? actionCamera : config.restingCamera
            return switchTo(target, at: time, cutAt: time, reason: "auto-resume", confidence: 1, manual: true)
        case .wide:
            return switchTo(.wide, at: time, cutAt: time, reason: "manual", confidence: 1, manual: true)
        case .tele:
            return switchTo(.tele, at: time, cutAt: time, reason: "manual", confidence: 1, manual: true)
        }
    }

    /// Feed one analysed frame. Returns a decision when the program camera should change.
    func process(_ f: FrameFeatures) -> DirectorDecision? {
        let t = f.hostTime
        let baseline = currentBaseline(at: t)
        lastBaseline = baseline
        let ratio = f.wideMotion / baseline
        lastMotionRatio = ratio

        // A frame where the whole picture changed tells us nothing about the play.
        let ignored = f.globalChange == true
        let game = context.update(f, config: config)
        // Away from a pitch (and only when the roles can be trusted), a play needs stronger evidence.
        let strict = game.reliable && !game.pitchLikely
        let factor = strict ? max(config.offPitchFactor, 1) : 1
        let motionHot = !ignored && ratio >= config.actionMotionRatio * factor
            && f.wideActiveFraction >= config.actionActiveFraction * factor
        let runnersHot = !ignored && Double(f.movers) >= Double(config.actionMovers) * factor
        let batterHot = !ignored && game.reliable && game.pitchLikely && game.batterRunningFor != nil
        let pitcherHot = !ignored && game.reliable && game.pitchLikely
            && (game.pitcherRunningFor ?? 0) + 1e-6 >= config.pitcherRunHold
        let isHot = motionHot || runnersHot
        let isCalm = !ignored && ratio <= config.calmMotionRatio && f.movers == 0

        var decision: DirectorDecision?
        let canSwitch = t - lastSwitch >= config.minShotDuration
        var trace = DirectorTrace(ratio: ratio, baseline: baseline, motionHot: motionHot, runnersHot: runnersHot,
                                  calm: isCalm, ignored: ignored, mode: mode.rawValue)
        if config.useRoles {
            trace.context = Self.describe(game, config: config)
            trace.pitchLikely = game.reliable && game.pitchLikely
            trace.batterRunningFor = game.batterRunningFor
            trace.pitcherRunningFor = game.pitcherRunningFor
        }
        let tolerance = config.dropoutTolerance

        switch state {
        case .resting:
            // Only learn the baseline while nothing is happening.
            if !isHot && !ignored { addBaselineSample(f.wideMotion, at: t) }

            hot.update(on: isHot, at: t, tolerance: tolerance)
            // The batter running right after a pitch is the surest sign of a ball in play, and quick.
            if batterHot, let running = game.batterRunningFor, running + 1e-6 >= config.batterRunHold { // frame times are sums of 0.1 s steps
                if !canSwitch {
                    trace.blocker = String(format: "min shot length %.1f / %.1f s", t - lastSwitch, config.minShotDuration)
                } else {
                    decision = startAction(at: t, since: t - running, reason: "ballInPlay:batter", confidence: 0.95)
                }
            } else if pitcherHot, let running = game.pitcherRunningFor {
                if !canSwitch {
                    trace.blocker = String(format: "min shot length %.1f / %.1f s", t - lastSwitch, config.minShotDuration)
                } else {
                    decision = startAction(at: t, since: t - running, reason: "ballInPlay:pitcher", confidence: 0.9)
                }
            } else if let since = hot.since {
                trace.hotFor = t - since
                if isHot, t - since >= config.triggerHold, hot.isSolid {
                    if !canSwitch {
                        trace.blocker = String(format: "min shot length %.1f / %.1f s", t - lastSwitch, config.minShotDuration)
                    } else {
                        var confidence = min(1, max(ratio / (config.actionMotionRatio * 2), Double(f.movers) / Double(config.actionMovers * 2)))
                        if game.reliable { confidence = min(1, confidence * (game.pitchLikely ? 1.2 : 0.8)) }
                        decision = startAction(at: t, since: since, reason: "ballInPlay:\(runnersHot ? "runners" : "motion")",
                                               confidence: confidence)
                    }
                }
            }

        case .action:
            trace.playFor = t - actionStartedAt
            // Hindsight veto: the "play" died almost immediately.
            if config.vetoWindow > 0, t - actionDetectedAt <= config.vetoWindow {
                trace.vetoLeft = config.vetoWindow - (t - actionDetectedAt)
                // With the roles: the pitcher and batter have stayed set since before the "play" began and
                // nobody is running. A pitch and a swing make plenty of motion but end exactly like this.
                let battery = config.roleVeto && game.reliable && game.pitchLikely && actionReason != "ballInPlay:batter"
                    && (game.settledFor ?? 0) >= t - actionStartedAt && game.batterRunningFor == nil
                    && f.movers == 0 && !runnersHot
                if isCalm || battery {
                    if vetoCalmSince == nil { vetoCalmSince = t }
                    if let since = vetoCalmSince, t - since >= config.vetoCalmHold {
                        decision = veto(at: t)
                        trace.playFor = nil
                        trace.vetoLeft = nil
                        break
                    }
                } else {
                    vetoCalmSince = nil
                }
            }
            calm.update(on: isCalm, at: t, tolerance: tolerance)
            // Pitcher back on the mound and a batter in the box, both still: the play is over, even if
            // fielders and runners are still jogging back. Not while a burst of motion is going on.
            let needsSet = config.returnNeedsSet && game.reliable
            let settledNow = needsSet ? game.boxSettledFor : game.settledFor
            if game.reliable, !motionHot, let settled = settledNow, settled >= config.setReturnHold,
               t - actionStartedAt >= config.minWideDuration, canSwitch {
                state = .resting
                hot.reset()
                decision = autoSwitch(to: config.restingCamera, at: t, cutAt: t - settled + 0.5 * config.setReturnHold,
                                      reason: "deadBall:set", confidence: 0.9)
            } else if let since = calm.since {
                trace.calmFor = t - since
                let waitForSet = needsSet && t - actionStartedAt < config.setReturnFallback
                let hold = config.settleHold
                if waitForSet {
                    trace.blocker = String(format: "waiting for the next pitch set-up (%.0f / %.0f s)", t - actionStartedAt, config.setReturnFallback)
                } else if isCalm, t - since >= hold, calm.isSolid {
                    if t - actionStartedAt < config.minWideDuration {
                        trace.blocker = String(format: "min wide shot %.1f / %.1f s", t - actionStartedAt, config.minWideDuration)
                    } else if !canSwitch {
                        trace.blocker = String(format: "min shot length %.1f / %.1f s", t - lastSwitch, config.minShotDuration)
                    } else {
                        state = .resting
                        hot.reset()
                        let earliest = needsSet ? actionStartedAt + config.setReturnFallback : -Double.infinity
                        decision = autoSwitch(to: config.restingCamera, at: t, cutAt: max(since + 0.5 * hold, earliest),
                                              reason: "deadBall", confidence: min(1, config.calmMotionRatio / max(ratio, 0.01) / 2))
                    }
                }
            }
        }

        if decision == nil, let pending = pendingCamera, mode == .auto {
            pendingCamera = nil
            decision = switchTo(pending, at: t, cutAt: t, reason: "settings", confidence: 1, manual: true)
        }
        if mode != .auto, trace.blocker == nil, (trace.hotFor ?? 0) >= config.triggerHold || (trace.calmFor ?? 0) >= config.settleHold {
            trace.blocker = "manual mode (\(mode.label))"
        }
        lastTrace = trace
        return decision
    }

    // MARK: - Private

    private func startAction(at t: Double, since: Double, reason: String, confidence: Double) -> DirectorDecision? {
        state = .action
        actionStartedAt = since
        calm.reset()
        let previousSwitch = lastSwitch
        let decision = autoSwitch(to: actionCamera, at: t, cutAt: since - config.cutLeadTime, reason: reason, confidence: confidence)
        actionDetectedAt = t
        actionReason = reason
        actionCutAt = decision?.cutHostTime ?? t
        actionCutEmitted = decision != nil
        lastSwitchBeforeAction = previousSwitch
        vetoCalmSince = nil
        return decision
    }

    private static func describe(_ g: GameContext.Reading, config: DirectorConfig) -> String {
        guard g.reliable else {
            return g.sinceSetup == nil ? "roles: pitch set-up not seen yet, using motion and runners only"
                                       : "roles: set-up not seen for a while, using motion and runners only"
        }
        if let run = g.batterRunningFor { return String(format: "BATTER RUNNING %.1f s", run) }
        if let run = g.pitcherRunningFor { return String(format: "PITCHER FIELDING %.1f s", run) }
        if g.pitchLikely, let s = g.sinceSetup {
            if let settled = g.settledFor { return String(format: "pitcher and batter set %.1f s", settled) }
            return String(format: "pitch set up %.0f s ago: a play is possible", s)
        }
        return String(format: "no pitch set up for %.0f s (mound visit, break?): a play needs %.0f× the evidence",
                      g.sinceSetup ?? 0, config.offPitchFactor)
    }

    /// A run of frames where a condition holds, tolerating short dropouts.
    private struct Streak {
        private(set) var since: Double?
        private var lastOn: Double = -.infinity
        private var onFrames = 0
        private var frames = 0

        /// Enough of the streak's frames are "on" (gaps are tolerated, not ignored).
        var isSolid: Bool { frames > 0 && Double(onFrames) / Double(frames) >= DirectorConfig.streakMinFraction }

        mutating func update(on: Bool, at t: Double, tolerance: Double) {
            if on {
                if since == nil { since = t; onFrames = 0; frames = 0 }
                lastOn = t
            } else if since != nil, t - lastOn > tolerance {
                reset()
                return
            }
            guard since != nil else { return }
            frames += 1
            if on { onFrames += 1 }
        }

        mutating func reset() { since = nil; lastOn = -.infinity; onFrames = 0; frames = 0 }
    }

    private func veto(at t: Double) -> DirectorDecision? {
        state = .resting
        hot.reset()
        calm.reset()
        vetoCalmSince = nil
        guard actionCutEmitted, mode == .auto, programCamera != config.restingCamera else { return nil }
        actionCutEmitted = false
        programCamera = config.restingCamera
        // The vetoed switch shouldn't count against minShotDuration.
        lastSwitch = lastSwitchBeforeAction
        return DirectorDecision(camera: config.restingCamera, hostTime: t, cutHostTime: actionCutAt,
                                reason: "veto", confidence: 1, isManual: false, isVeto: true)
    }

    private func autoSwitch(to camera: CameraRole, at t: Double, cutAt: Double, reason: String, confidence: Double) -> DirectorDecision? {
        guard mode == .auto else { return nil }
        // Back-dated cut can't go before the previous switch.
        let cut = max(cutAt, lastSwitch + 0.05)
        return switchTo(camera, at: t, cutAt: min(cut, t), reason: reason, confidence: confidence, manual: false)
    }

    private func switchTo(_ camera: CameraRole, at t: Double, cutAt: Double, reason: String, confidence: Double, manual: Bool) -> DirectorDecision? {
        guard camera != programCamera else { return nil }
        programCamera = camera
        lastSwitch = t
        return DirectorDecision(camera: camera, hostTime: t, cutHostTime: cutAt, reason: reason, confidence: confidence, isManual: manual)
    }

    private func addBaselineSample(_ v: Double, at t: Double) {
        baselineSamples.append((t, v))
        let cutoff = t - config.baselineWindow
        if let first = baselineSamples.first, first.t < cutoff {
            baselineSamples.removeAll { $0.t < cutoff }
        }
    }

    /// 60th percentile of recent calm motion, floored.
    private func currentBaseline(at t: Double) -> Double {
        guard baselineSamples.count >= 10 else { return max(config.baselineFloor, 0.01) }
        let sorted = baselineSamples.map { $0.v }.sorted()
        let p = sorted[Int(Double(sorted.count - 1) * 0.6)]
        return max(config.baselineFloor, p)
    }
}
