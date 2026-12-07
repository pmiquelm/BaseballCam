import Foundation

/// `DirectorLab pitchtiming-selftest`: checks BaseballCam/Shared/PitchTiming.swift: which radar
/// readings are shown as pitches, and when a new count from PitchTracker appears.
enum PitchTimingSelfTest {
    static func run() throws {
        var failures: [String] = []
        func check(_ ok: Bool, _ what: String) { if !ok { failures.append(what) } }
        func near(_ a: Double?, _ b: Double) -> Bool { a.map { abs($0 - b) < 0.001 } ?? false }

        func state(pitches: Int, balls: Int, strikes: Int, batter: String = "Ana", outs: Int = 0,
                   inPlay: Bool? = nil, pitcher: String = "Pia") -> ScoreBugState {
            var s = ScoreBugState()
            s.gameId = "g1"; s.inning = 3; s.half = "top"; s.outs = outs
            s.balls = balls; s.strikes = strikes; s.bases = [false, false, false]; s.inPlay = inPlay
            s.away = .init(name: "Away", short: "AWY", runs: 1); s.home = .init(name: "Home", short: "HOM", runs: 2)
            s.pitcher = .init(name: pitcher, pitches: pitches)
            s.batter = .init(name: batter, number: "7", line: "")
            return s
        }

        let timing = PitchTiming()  // speed 1.0 s after the reading, count 1.5 s after that
        _ = timing.liveChange(state(pitches: 10, balls: 0, strikes: 0), tapTime: 50, now: 52)

        // A pitch, the ball off the bat, the throw back: only the first is shown.
        let pitch = timing.radarReading(speed: 70, unit: .mph, at: 100)
        check(pitch.role == .pitch && near(pitch.showAt, 101), "pitch: \(pitch)")
        let hit = timing.radarReading(speed: 84, unit: .mph, at: 100.4)
        check(hit.role == .followUp && hit.showAt == nil, "exit velocity: \(hit)")
        let throwBack = timing.radarReading(speed: 45, unit: .mph, at: 103.5)
        check(throwBack.role == .followUp, "throw back: \(throwBack)")
        check(timing.radarReading(speed: 12, unit: .mph, at: 110).role == .outOfRange, "12 mph is no pitch")
        check(timing.radarReading(speed: 140, unit: .mph, at: 111).role == .outOfRange, "140 mph is no pitch")

        // The strike, tapped 2 s after the pitch: shown 2.5 s after the reading.
        var strike = timing.liveChange(state(pitches: 11, balls: 0, strikes: 1), tapTime: 102, now: 105)
        check(strike.anchor == .radar && near(strike.at, 102.5) && near(strike.pitchAt, 100), "strike: \(strike)")
        // The pitch's reading comes with it, for the sheet: the pitch, not the ball off the bat.
        check(near(strike.reading?.t, 100) && near(strike.reading?.mph, 70), "strike's reading: \(strike)")

        // Two more pitches with readings (scorer 2 s behind), then one the radar missed.
        for (i, t) in [130.0, 160.0].enumerated() {
            check(timing.radarReading(speed: 68 + Double(i), unit: .mph, at: t).role == .pitch, "pitch at \(t)")
            strike = timing.liveChange(state(pitches: 12 + i, balls: 1 + i, strikes: 1), tapTime: t + 2, now: t + 4)
            check(strike.anchor == .radar && near(strike.at, t + 2.5), "ball at \(t): \(strike)")
        }
        let missed = timing.liveChange(state(pitches: 14, balls: 2, strikes: 2), tapTime: 192, now: 194)
        check(missed.anchor == .estimated && near(missed.at, 192.5) && missed.reading == nil, "no reading, usual tap delay: \(missed)")

        // Much faster than this pitcher (68-70 mph): not shown. The same speed again: believed.
        let odd = timing.radarReading(speed: 88, unit: .mph, at: 220)
        check(odd.role == .outlier && odd.showAt == nil, "outlier: \(odd)")
        // The outlier opened a burst too: a throw right after isn't shown as a pitch.
        check(timing.radarReading(speed: 50, unit: .mph, at: 222).role == .followUp, "throw after an outlier")
        check(timing.radarReading(speed: 87, unit: .mph, at: 240).role == .pitch, "the same fast speed twice")

        // A ball in play keeps the scorer's timing (no spoilers), and uses up its reading.
        _ = timing.liveChange(state(pitches: 15, balls: 2, strikes: 2), tapTime: 241, now: 243)
        check(timing.radarReading(speed: 70, unit: .mph, at: 270).role == .pitch, "pitch before in play")
        let inPlay = timing.liveChange(state(pitches: 16, balls: 2, strikes: 2, inPlay: true), tapTime: 273, now: 275)
        check(inPlay.anchor == .tap && near(inPlay.at, 273), "in play: \(inPlay)")
        // ...but still reports the reading: its speed is the pitch's, whatever the timing.
        check(near(inPlay.reading?.t, 270) && near(inPlay.reading?.mph, 70), "in play's reading: \(inPlay)")
        let result = timing.liveChange(state(pitches: 16, balls: 0, strikes: 0, batter: "Bea", outs: 1),
                                       tapTime: 280, now: 282)
        check(result.anchor == .tap && near(result.at, 280) && result.reading == nil, "result of the play: \(result)")
        // Next pitch missed by the radar: the in-play reading isn't reused.
        let next = timing.liveChange(state(pitches: 17, balls: 1, strikes: 0, batter: "Bea", outs: 1),
                                     tapTime: 283, now: 285)
        check(next.anchor == .estimated, "old reading reused: \(next)")

        // A strikeout keeps the scorer's timing.
        check(timing.radarReading(speed: 69, unit: .mph, at: 300).role == .pitch, "pitch before strikeout")
        _ = timing.liveChange(state(pitches: 18, balls: 1, strikes: 2, batter: "Bea", outs: 1), tapTime: 302, now: 304)
        check(timing.radarReading(speed: 69, unit: .mph, at: 330).role == .pitch, "strikeout pitch")
        let k = timing.liveChange(state(pitches: 19, balls: 0, strikes: 0, batter: "Cy", outs: 2), tapTime: 332, now: 334)
        check(k.anchor == .tap && near(k.at, 332), "strikeout: \(k)")

        // No tap time: from when it arrived. km/h works too.
        check(timing.liveChange(state(pitches: 19, balls: 0, strikes: 0, batter: "Cy", outs: 2, pitcher: "Rio"),
                                tapTime: nil, now: 340).anchor == .arrival, "no tap time")
        check(timing.radarReading(speed: 113, unit: .kmh, at: 360).role == .pitch, "113 km/h is a pitch")
        // A km/h reading reaches the sheet in mph.
        let kmh = timing.liveChange(state(pitches: 20, balls: 1, strikes: 0, batter: "Cy", outs: 2, pitcher: "Rio"), tapTime: 362, now: 364)
        check(near(kmh.reading?.mph, 113 / 1.609344), "km/h reading in mph: \(kmh)")

        if failures.isEmpty {
            print("Pitch timing OK")
        } else {
            throw LabError("Pitch timing self-test failed:\n  " + failures.joined(separator: "\n  "))
        }
    }
}
