import Foundation

/// Scores a director run (its switches.json) against a clip's ground truth (Tools/Bench/truth/<clip>.json).
///
/// Ground truth lists the plays a person marked while watching the clip, in clip time (seconds):
///   { "clip": "SDBM", "complete": true,
///     "plays": [ { "start": 19.2, "end": 41.0, "kind": "inPlay", "note": "grounder to short" } ] }
/// `start` is the moment the play starts (bat contact, the runner breaking on a steal), `end` the moment it's over
/// (the ball back to the pitcher, players walking back). Kinds:
///   - `inPlay`: the ball was hit into play, outs included. The director must go wide.
///   - `steal`, `wildPitch` (passed balls too), `pickoff`: action without a hit. The director should go wide.
///     `live` is the older label for all three.
///   - `walk`, `unsure`: either is fine; a cut to wide here is neither caught nor false.
/// Any time not inside a play is "nothing happening": a cut to wide there is a false cut.
/// `complete` = someone watched the whole clip, so plays nobody listed really didn't happen, and the plays left in
/// the file are confirmed. Until then, plays with `"checked": false` are not confirmed (no type given yet)
/// and are ignored.
enum Score {
    struct Truth: Codable {
        var clip: String
        var complete: Bool
        var plays: [Play]
    }
    struct Play: Codable {
        var start: Double
        var end: Double
        var kind: String
        var note: String?
        /// false = not confirmed by a person yet (older files hold plays drafted from the director's own cuts):
        /// ignored, or the director would be scored against itself.
        var checked: Bool?
        var wanted: Bool { ["inPlay", "steal", "wildPitch", "pickoff", "live"].contains(kind) }
    }
    struct Switch: Codable { var t: Double; var camera: String; var reason: String? }
    struct Switches: Codable { var switches: [Switch] }

    struct PlayResult: Codable {
        var start: Double
        var kind: String
        var note: String?
        /// Cut to wide this many seconds after the play started (nil = missed).
        var cutDelay: Double?
        /// Back to the zoom this many seconds after the play ended (negative = while it was still on).
        var returnDelay: Double?
    }
    struct ClipResult: Codable {
        var clip: String
        var complete: Bool
        var plays: Int
        var caught: Int
        var missed: [Double]
        var falseCuts: [Double]
        var medianCutDelay: Double?
        var medianReturnDelay: Double?
        var details: [PlayResult]
    }

    /// A cut up to this long before the labelled start still counts (labels are made by eye).
    static let early = 1.0
    /// A wide cut up to this long after a play's end is part of that play, not a false cut.
    static let after = 2.0

    /// `drafts`: unchecked plays, left out of the score but not counted as false cuts either (the clip isn't
    /// labelled yet there).
    static func score(switches: [Switch], truth: Truth, drafts: [Play] = []) -> ClipResult {
        let cuts = switches.sorted { $0.t < $1.t }
        let wides = cuts.filter { $0.camera == "wide" }
        var details: [PlayResult] = []
        for play in truth.plays.sorted(by: { $0.start < $1.start }) where play.wanted {
            var r = PlayResult(start: play.start, kind: play.kind, note: play.note)
            // Caught: on the wide camera at some point during the play (already wide when it started counts too).
            let wideAtStart = cuts.last { $0.t <= play.start - early }?.camera == "wide"
            if wideAtStart {
                r.cutDelay = 0
            } else if let cut = wides.first(where: { $0.t >= play.start - early && $0.t <= play.end }) {
                r.cutDelay = round1(cut.t - play.start)
            }
            if r.cutDelay != nil, let back = cuts.first(where: { $0.camera != "wide" && $0.t > play.start }) {
                r.returnDelay = round1(back.t - play.end)
            }
            details.append(r)
        }
        let falseCuts = wides.filter { cut in
            !(truth.plays + drafts).contains { cut.t >= $0.start - early && cut.t <= $0.end + after }
        }.map { round1($0.t) }
        let caught = details.filter { $0.cutDelay != nil }
        return ClipResult(clip: truth.clip, complete: truth.complete, plays: details.count, caught: caught.count,
                          missed: details.filter { $0.cutDelay == nil }.map(\.start), falseCuts: falseCuts,
                          medianCutDelay: median(caught.compactMap(\.cutDelay)),
                          medianReturnDelay: median(caught.compactMap(\.returnDelay)), details: details)
    }

    static func run(runFolder: URL, truthURL: URL, jsonOut: URL?) throws {
        var truth = try JSONDecoder().decode(Truth.self, from: Data(contentsOf: truthURL))
        var drafts: [Play] = []
        if !truth.complete {
            drafts = truth.plays.filter { $0.checked == false }
            truth.plays.removeAll { $0.checked == false }
        }
        let switchesURL = runFolder.pathExtension == "json" ? runFolder : runFolder.appendingPathComponent("switches.json")
        let switches = try JSONDecoder().decode(Switches.self, from: Data(contentsOf: switchesURL)).switches
        let result = score(switches: switches, truth: truth, drafts: drafts)
        print(describe(result))
        if let jsonOut {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(result).write(to: jsonOut)
        }
    }

    static func describe(_ r: ClipResult) -> String {
        var lines = ["\(r.clip): caught \(r.caught) of \(r.plays) plays, \(r.falseCuts.count) false cuts"
                     + (r.complete ? "" : " (truth not complete)")]
        if let d = r.medianCutDelay { lines.append("  cut to wide: median \(d) s after the play started") }
        if let d = r.medianReturnDelay { lines.append("  back to zoom: median \(d) s after the play ended") }
        for p in r.details {
            let what = p.cutDelay.map { "caught +\($0) s" + (p.returnDelay.map { ", back \($0 >= 0 ? "+" : "")\($0) s" } ?? "") }
                ?? "MISSED"
            lines.append("  \(timecode(p.start))  \(p.kind)  \(what)" + (p.note.map { "  (\($0))" } ?? ""))
        }
        for t in r.falseCuts { lines.append("  \(timecode(t))  FALSE CUT to wide") }
        return lines.joined(separator: "\n")
    }

    private static func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 + 0 }  // + 0: no "-0.0"
    private static func median(_ v: [Double]) -> Double? {
        guard !v.isEmpty else { return nil }
        let s = v.sorted()
        return round1(s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2)
    }
}
