import Foundation

/// When the pitch speed and the new count appear, broadcast style: the speed a moment after the ball
/// reaches the catcher, the count shortly after that, both timed from the radar's reading of the pitch.
///
/// It also decides which radar readings are pitches. Everything is logged, but only a pitch is shown:
/// - **Out of range**: too slow or too fast to be a pitch (a lob, a glove, noise).
/// - **Follow-up**: anything within a few seconds after a reading. The radar can catch the pitch and
///   then the ball off the bat (exit velocity) or the catcher's throw back: only the first is the pitch.
/// - **Outlier**: much faster than this pitcher has thrown, e.g. the radar missed the pitch and caught
///   the hit. Two such readings in a row at the same speed are believed (a harder thrower came in).
///
/// A count change from PitchTracker is matched to the radar reading of its pitch, and shown
/// `speedDelay + countDelay` after it. Without a reading, it's shown at the usual delay after the
/// scorer's tap, learned from the pitches that did have one; before anything is learned, from the
/// tap itself. Only a plain ball, strike or foul (same batter, nothing else changed) is timed from the
/// pitch: a ball in play, a strikeout or a walk keeps the scorer's timing, so the graphic never tells
/// viewers how a play ends before they've seen it.
///
/// Times are host-clock seconds. Not thread-safe: the app uses it on the main queue.
/// No UIKit, no Bluetooth: DirectorLab tests it (`pitchtiming-selftest`).
final class PitchTiming {
    struct Config: Equatable {
        /// From the radar's reading to the speed appearing (the reading arrives with the ball in the air).
        var speedDelay = 1.0
        /// From the speed appearing to the new count appearing.
        var countDelay = 1.5
        /// Pitches outside this range (mph) are not shown.
        var minPitchMph = 25.0
        var maxPitchMph = 110.0
        /// Readings this soon after another one are not pitches (exit velocity, the throw back).
        var followUpWindow = 5.0
        /// A reading this much faster than the pitcher's fastest recent pitch is an outlier.
        var outlierFactor = 1.15
        /// How long before the scorer's tap the pitch may have been, and how far the two phones'
        /// clocks may disagree.
        var matchWindow = 12.0
        var clockSlack = 1.0
    }

    enum Role: String, Codable {
        case pitch, followUp, outOfRange, outlier
    }

    struct RadarVerdict: Equatable {
        var role: Role
        /// Host time to show the speed from, nil when it isn't shown.
        var showAt: Double?
        /// Why it isn't a pitch, for the log.
        var note: String?
    }

    enum Anchor: String, Codable {
        /// Timed from the radar reading of this pitch.
        case radar
        /// No reading: timed from the scorer's tap, minus their usual delay.
        case estimated
        /// From the scorer's tap (not a plain pitch, or nothing learned yet).
        case tap
        /// No tap time: from when it arrived.
        case arrival
    }

    /// The radar reading a pitch from the live score was matched to.
    struct MatchedReading: Equatable {
        /// Host time of the reading.
        var t: Double
        var mph: Double
    }

    struct LiveTiming: Equatable {
        /// Host time to show the change from (before the stream-delay limit is applied).
        var at: Double
        var anchor: Anchor
        /// Host time of the matched radar reading, when the change is timed from it.
        var pitchAt: Double?
        /// The reading of the pitch this change added, whenever there is one: also for a ball in play,
        /// a strikeout or a walk, which keep the scorer's timing. Its speed goes to the sheet with the
        /// pitch's id (`SheetOutbox`).
        var reading: MatchedReading? = nil
    }

    var config = Config()

    private struct Reading { let t: Double; let mph: Double; var used = false }
    private var pitches: [Reading] = []
    /// First in-range reading of the current burst (pitch, then maybe the hit or the throw back).
    private var burstStart: Double = -.infinity
    /// Recent shown pitch speeds (mph) of the current pitcher.
    private var history: [(t: Double, mph: Double)] = []
    private var lastOutlier: (t: Double, mph: Double)?
    /// Seconds from radar reading to scorer's tap, for matched pitches.
    private var tapLags: [Double] = []
    private var last: ScoreBugState?

    init(config: Config = Config()) { self.config = config }

    // MARK: - Radar

    func radarReading(speed: Double, unit: SpeedUnit, at t: Double) -> RadarVerdict {
        let mph = unit == .kmh ? speed / 1.609344 : speed
        guard mph >= config.minPitchMph, mph <= config.maxPitchMph else {
            return RadarVerdict(role: .outOfRange, showAt: nil,
                                note: mph < config.minPitchMph ? "too slow for a pitch" : "too fast for a pitch")
        }
        let sinceBurst = t - burstStart
        if sinceBurst >= 0, sinceBurst < config.followUpWindow {
            let note = sinceBurst < 1.5 ? String(format: "%.1f s after the pitch: probably off the bat", sinceBurst)
                                        : String(format: "%.1f s after the pitch: probably a throw", sinceBurst)
            return RadarVerdict(role: .followUp, showAt: nil, note: note)
        }
        burstStart = t
        history.removeAll { t - $0.t > 15 * 60 }
        if history.count > 8 { history.removeFirst(history.count - 8) }
        if history.count >= 3, let fastest = history.map({ $0.mph }).max(), mph > fastest * config.outlierFactor {
            // The same "outlier" twice in a row: a harder thrower, not a glitch.
            if let o = lastOutlier, t - o.t < 120, abs(o.mph - mph) <= o.mph * 0.08 {
                history.removeAll()
            } else {
                lastOutlier = (t, mph)
                return RadarVerdict(role: .outlier, showAt: nil,
                                    note: String(format: "much faster than this pitcher's %.0f mph", fastest))
            }
        }
        lastOutlier = nil
        history.append((t, mph))
        pitches.append(Reading(t: t, mph: mph))
        pitches.removeAll { t - $0.t > 120 }
        return RadarVerdict(role: .pitch, showAt: t + config.speedDelay, note: nil)
    }

    // MARK: - Live score

    /// When to show a live score change. `tapTime` is the scorer's tap on the host clock (nil if
    /// unknown), `now` when it arrived here.
    func liveChange(_ state: ScoreBugState?, tapTime: Double?, now: Double) -> LiveTiming {
        let previous = last
        last = state
        if let p = previous?.pitcher?.name, let n = state?.pitcher?.name, p != n { history.removeAll(); lastOutlier = nil }
        guard let tap = tapTime else { return LiveTiming(at: now, anchor: .arrival) }
        guard let previous, let state, Self.pitchCountAdded(from: previous, to: state) else {
            return LiveTiming(at: tap, anchor: .tap)
        }
        // This pitch used up the newest reading before the tap, and anything older is stale.
        let match = pitches.lastIndex { !$0.used && $0.t <= tap + config.clockSlack && tap - $0.t <= config.matchWindow }
        if let i = match {
            for j in 0...i { pitches[j].used = true }
        }
        let reading = match.map { MatchedReading(t: pitches[$0].t, mph: pitches[$0].mph) }
        guard Self.isPlainPitch(from: previous, to: state) else { return LiveTiming(at: tap, anchor: .tap, reading: reading) }
        let shownAfterPitch = config.speedDelay + config.countDelay
        if let i = match {
            let pitchAt = pitches[i].t
            tapLags.append(tap - pitchAt)
            if tapLags.count > 15 { tapLags.removeFirst() }
            return LiveTiming(at: pitchAt + shownAfterPitch, anchor: .radar, pitchAt: pitchAt, reading: reading)
        }
        if tapLags.count >= 3 {
            let lag = min(max(tapLags.sorted()[tapLags.count / 2], 0), 8)
            return LiveTiming(at: tap - lag + shownAfterPitch, anchor: .estimated)
        }
        return LiveTiming(at: tap, anchor: .tap)
    }

    /// One more pitch was thrown (or, from an older PitchTracker without pitch counts, one more ball
    /// or strike), by the same pitcher in the same half-inning.
    static func pitchCountAdded(from a: ScoreBugState, to b: ScoreBugState) -> Bool {
        guard a.inning == b.inning, a.half == b.half, a.pitcher?.name == b.pitcher?.name,
              (a.gameId ?? a.gameKey) == (b.gameId ?? b.gameKey) else { return false }
        if let p = a.pitcher?.pitches, let q = b.pitcher?.pitches { return q == p + 1 }
        return (b.balls ?? 0) + (b.strikes ?? 0) == (a.balls ?? 0) + (a.strikes ?? 0) + 1
    }

    /// A ball, strike or foul: the same batter is still up and nothing but the count changed.
    static func isPlainPitch(from a: ScoreBugState, to b: ScoreBugState) -> Bool {
        b.inPlay != true && a.batter?.name == b.batter?.name && a.batter?.number == b.batter?.number
            && a.outs == b.outs && a.bases == b.bases
            && a.home?.runs == b.home?.runs && a.away?.runs == b.away?.runs
    }
}
