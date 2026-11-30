import Foundation

/// What the player roles say about the game right now, smoothed over time, for the director.
///
/// The idea: **a ball in play needs a pitch.** A pitch needs a pitcher on the mound and a batter at the
/// plate. So when the director has seen that set-up in the last few seconds, a burst of motion or a batter
/// running is very likely a play. When it hasn't (a mound visit, a pitching change, the teams swapping
/// between innings, warm-up pitches with nobody batting, a timeout, someone walking past the camera),
/// motion and running need much stronger evidence before cutting to wide. After a play, the same set-up
/// coming back (pitcher on the mound, batter in the box, both still) means it's over, even while
/// fielders and runners are still jogging back.
///
/// Roles can be wrong or missing (an odd camera angle, a crowded plate, early in the game), so the
/// context only acts once it's **reliable**: the plate and mound are learned and the full set-up has
/// been seen recently. Otherwise the director works from motion and runners alone, as before.
struct GameContext {
    /// Last time the pitch set-up (pitcher and batter both found) was seen.
    private(set) var lastSetup: Double = -.infinity
    private var setupFrames: [Double] = []
    private var fullSetupFrames: [Double] = []
    /// Last time the full set-up (with the batter found) was seen: what makes the roles reliable.
    private var lastFullSetup: Double = -.infinity
    /// Last time a batter was found at the plate.
    private var lastBatterAtPlate: Double = -.infinity
    private var batterRun = Run()
    private var lastBatterDistance: (d: Double, t: Double)?
    private var batterGlitchUntil = -Double.infinity
    private var settled = Run()
    private var pitcherRun = Run()
    private var boxSettled = Run()
    private var pitcherOnMoundAt = -Double.infinity

    struct Reading {
        /// The context can be trusted on this footage.
        var reliable: Bool
        /// A pitch set-up was seen within `pitchContextWindow`.
        var pitchLikely: Bool
        /// Seconds since the set-up was last seen (nil = never).
        var sinceSetup: Double?
        /// The batter has been running for this long (seconds), nil if not running.
        var batterRunningFor: Double?
        /// Pitcher on the mound and batter at the plate, both still, for this long (seconds).
        var settledFor: Double?
        /// The pitcher has been sprinting off the mound for this long (seconds), nil if not.
        var pitcherRunningFor: Double? = nil
        /// Pitcher on the mound, batter in the box and umpire behind the plate, all still, for this long:
        /// the next pitch is being set up, so the last play is surely over.
        var boxSettledFor: Double? = nil
    }

    mutating func update(_ f: FrameFeatures, config: DirectorConfig) -> Reading {
        let t = f.hostTime
        guard config.useRoles, let s = f.scene else {
            return Reading(reliable: false, pitchLikely: false, sinceSetup: nil, batterRunningFor: nil, settledFor: nil)
        }
        let learned = s.plateSamples >= RoleClassifier.samplesNeeded && s.moundSamples >= RoleClassifier.samplesNeeded
        // Roles stick to people who move away, so check where they are (older files: just presence).
        if t < lastSetup || t < lastBatterAtPlate { // time went backwards: a new video
            lastSetup = -.infinity; lastFullSetup = -.infinity; lastBatterAtPlate = -.infinity
        }
        let setup = s.pitcher && s.batter && (s.pitcherOnMound ?? true) && (s.batterAtPlate ?? true)
        if s.batter && (s.batterAtPlate ?? true) { lastBatterAtPlate = t }
        // The batter is often hidden behind the umpire and catcher (a backstop camera, the batter on the far
        // side of the plate). The pitcher on the mound with the catcher and umpire at the plate is a pitch
        // coming too, as long as someone was batting a moment ago: that keeps warm-ups between innings out.
        let hiddenBatter = s.pitcher && (s.pitcherOnMound ?? false) && s.catcher && s.umpire
            && t - lastBatterAtPlate <= 45
        // One frame can be a misdetection: count the set-up once it's in 3 of the last ~0.5 s of frames.
        if setup || hiddenBatter { setupFrames.append(t) }
        if setup { fullSetupFrames.append(t) }
        setupFrames.removeAll { t - $0 > 0.5 || t < $0 }
        fullSetupFrames.removeAll { t - $0 > 0.5 || t < $0 }
        if setupFrames.count >= 3 { lastSetup = t }
        if fullSetupFrames.count >= 3 { lastFullSetup = t }

        // Reliable: the field is learned and the roles have produced the set-up within the last couple of
        // minutes, so missing it now means something (not that detection never works on this angle).
        let since = lastSetup.isFinite ? t - lastSetup : nil
        let reliable = learned && lastFullSetup.isFinite && t - lastFullSetup <= config.contextReliableWindow

        // A real runner moves away from the plate a little each frame: a sprint is about 2.5 batter heights a
        // second. Moving more than twice that is the "batter" label landing on someone else, and the speed
        // measured across that jump is junk too, so running is ignored for a moment. A jump away from the plate
        // also restarts the clock (that someone else was never the batter); a jump back towards it means the
        // label lost the runner, so the run so far still counts and just pauses.
        if let d = s.batterFromPlate {
            if let last = lastBatterDistance, t > last.t, abs(d - last.d) / max(t - last.t, 0.1) > 5 {
                if d > last.d { batterRun = Run() }
                batterGlitchUntil = t + 0.5
            }
            lastBatterDistance = (d, t)
        }
        // Running and leaving the plate: a batter stepping out, or their box jumping onto the umpire next to
        // them for a frame, can look fast but stays at the plate.
        let running = s.batter && (s.batterSpeed ?? 0) >= config.runnerSpeed
            && (s.batterFromPlate ?? .infinity) >= 0.8 && t >= batterGlitchUntil
        batterRun.update(on: running, at: t, tolerance: config.dropoutTolerance)
        // The pitcher sprinting off the mound right after a pitch is fielding the ball: a bunt, a comebacker,
        // covering first. It counts even when the batter is hidden behind the umpire and catcher. The sprint
        // must start within moments of standing on the mound: walking around between pitches is slow, and a
        // pitcher jogging off after the third out has walked off the mound first. More than 5 heights a second
        // is the label landing on someone else.
        if s.pitcher && (s.pitcherOnMound ?? false) { pitcherOnMoundAt = t }
        if t < pitcherOnMoundAt { pitcherOnMoundAt = -.infinity }
        let pitcherSpeed = s.pitcher ? (s.pitcherSpeed ?? 0) : 0
        let sprinting = pitcherSpeed >= config.runnerSpeed && pitcherSpeed <= 5
            && (pitcherRun.since != nil || t - pitcherOnMoundAt <= 1.5)
        pitcherRun.update(on: config.pitcherFielding && sprinting, at: t, tolerance: config.dropoutTolerance)
        let still = setup && (s.pitcherSpeed ?? 0) < 0.6 && (s.batterSpeed ?? 0) < 0.6
        settled.update(on: still, at: t, tolerance: config.dropoutTolerance)
        boxSettled.update(on: still && (s.umpire || !config.returnNeedsUmpire), at: t, tolerance: config.dropoutTolerance)

        return Reading(reliable: reliable,
                       pitchLikely: (since ?? .infinity) <= config.pitchContextWindow,
                       sinceSetup: since,
                       batterRunningFor: batterRun.since.map { t - $0 },
                       settledFor: settled.since.map { t - $0 },
                       pitcherRunningFor: pitcherRun.since.map { t - $0 },
                       boxSettledFor: boxSettled.since.map { t - $0 })
    }

    mutating func reset() { self = GameContext() }

    /// A run of frames where a condition holds, tolerating short dropouts.
    private struct Run {
        private(set) var since: Double?
        private var lastOn: Double = -.infinity

        mutating func update(on: Bool, at t: Double, tolerance: Double) {
            if on {
                if since == nil || t < lastOn { since = t }
                lastOn = t
            } else if since != nil, t - lastOn > tolerance {
                since = nil
            }
        }
    }
}
