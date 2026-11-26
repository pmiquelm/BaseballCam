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
    /// A person moving faster than this (frame-widths/sec) counts as running.
    var moverSpeed: Double = 0.10
    /// This many runners alone triggers "ball in play".
    var actionMovers: Int = 2
    /// Action must persist this long before switching to wide.
    var triggerHold: Double = 0.5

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

    /// The shot used between plays (pitcher/batter).
    var restingCamera: CameraRole = .tele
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

/// State machine that turns per-frame features into camera switches.
///
///   resting (zoom) --[sustained motion burst or ≥2 runners]--> action (wide)
///   action (wide)  --[calm for settleHold, after minWideDuration]--> resting (zoom)
///
/// The motion baseline is learned continuously from resting periods only, so it
/// adapts to wind in the trees, flags, crowd movement etc.
final class DirectorEngine {
    var config: DirectorConfig {
        didSet { if config.restingCamera != oldValue.restingCamera, state == .resting, mode == .auto { pendingCamera = config.restingCamera } }
    }

    private(set) var state: PlayState = .resting
    private(set) var programCamera: CameraRole
    private(set) var mode: DirectorMode = .auto

    private var baselineSamples: [(t: Double, v: Double)] = []
    private var hotSince: Double?
    private var calmSince: Double?
    private var lastSwitch: Double = -.infinity
    private var actionStartedAt: Double = 0
    private var actionDetectedAt: Double = 0
    private var actionCutAt: Double = 0
    private var actionCutEmitted = false
    private var lastSwitchBeforeAction: Double = -.infinity
    private var vetoCalmSince: Double?
    private var pendingCamera: CameraRole?

    /// Latest score for the HUD: motion / baseline.
    private(set) var lastMotionRatio: Double = 0
    private(set) var lastBaseline: Double = 0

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
            hotSince = nil
            calmSince = nil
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

        let motionHot = ratio >= config.actionMotionRatio && f.wideActiveFraction >= config.actionActiveFraction
        let runnersHot = f.movers >= config.actionMovers
        let isHot = motionHot || runnersHot
        let isCalm = ratio <= config.calmMotionRatio && f.movers == 0

        var decision: DirectorDecision?
        let canSwitch = t - lastSwitch >= config.minShotDuration

        switch state {
        case .resting:
            // Only learn the baseline while nothing is happening.
            if !isHot { addBaselineSample(f.wideMotion, at: t) }

            if isHot {
                if hotSince == nil { hotSince = t }
                if let since = hotSince, t - since >= config.triggerHold, canSwitch {
                    state = .action
                    actionStartedAt = since
                    calmSince = nil
                    let confidence = min(1, max(ratio / (config.actionMotionRatio * 2), Double(f.movers) / Double(config.actionMovers * 2)))
                    let reason = runnersHot ? "runners" : "motion"
                    let previousSwitch = lastSwitch
                    decision = autoSwitch(to: actionCamera, at: t, cutAt: since - config.cutLeadTime,
                                          reason: "ballInPlay:\(reason)", confidence: confidence)
                    actionDetectedAt = t
                    actionCutAt = decision?.cutHostTime ?? t
                    actionCutEmitted = decision != nil
                    lastSwitchBeforeAction = previousSwitch
                    vetoCalmSince = nil
                }
            } else {
                hotSince = nil
            }

        case .action:
            // Hindsight veto: the "play" died almost immediately.
            if config.vetoWindow > 0, t - actionDetectedAt <= config.vetoWindow {
                if isCalm {
                    if vetoCalmSince == nil { vetoCalmSince = t }
                    if let since = vetoCalmSince, t - since >= config.vetoCalmHold {
                        decision = veto(at: t)
                        break
                    }
                } else {
                    vetoCalmSince = nil
                }
            }
            if isCalm {
                if calmSince == nil { calmSince = t }
                if let since = calmSince, t - since >= config.settleHold, t - actionStartedAt >= config.minWideDuration, canSwitch {
                    state = .resting
                    hotSince = nil
                    decision = autoSwitch(to: config.restingCamera, at: t, cutAt: since + 0.5 * config.settleHold,
                                          reason: "deadBall", confidence: min(1, config.calmMotionRatio / max(ratio, 0.01) / 2))
                }
            } else {
                calmSince = nil
            }
        }

        if decision == nil, let pending = pendingCamera, mode == .auto {
            pendingCamera = nil
            decision = switchTo(pending, at: t, cutAt: t, reason: "settings", confidence: 1, manual: true)
        }
        return decision
    }

    // MARK: - Private

    private func veto(at t: Double) -> DirectorDecision? {
        state = .resting
        hotSince = nil
        calmSince = nil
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
