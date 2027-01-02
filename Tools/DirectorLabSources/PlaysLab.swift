import Foundation

/// `directorlab plays <bench run> --calls <folder>[,<folder>]`: the director that decides once per pitch, live over the marked clips,
/// next to today's director on the same analyses. It plays back what the app would have at each moment: the analysed frames
/// (FieldSight's, next to the calls, or else analysis.jsonl of the bench run) and the pitch detector's calls at the time they were made
/// (the files swift_runs.py keeps).
/// Each clip is judged by the model that never saw it.
enum PlaysLab {
    private struct Calls: Decodable {
        struct Call: Decodable { var t: Double; var late: Double }
        var calls: [Call]
    }

    /// Where `speedtest --rule field --out <file>` leaves what FieldSight saw.
    static func field(_ result: String) -> String { result + ".field.jsonl" }

    private static func lines(_ text: String) throws -> [AnalysisLine] {
        let decoder = JSONDecoder()
        return try text.split(separator: "\n").map { try decoder.decode(AnalysisLine.self, from: Data($0.utf8)) }
    }

    static func today(_ lines: [AnalysisLine]) -> [SwitchEvent] {
        let engine = DirectorEngine(config: DirectorConfig())
        var collector = SwitchCollector(initialCamera: engine.programCamera)
        for line in lines {
            var f = line.features
            f.hostTime = line.t
            if let d = engine.process(f) { collector.add(d) }
        }
        return collector.switches
    }

    static func byPitch(_ lines: [AnalysisLine], calls: [(t: Double, said: Double)], judge: PlayJudge) -> (switches: [SwitchEvent], judged: [(t: Double, chance: Double)]) {
        let director = PitchDirector(judge: judge)
        var collector = SwitchCollector(initialCamera: director.programCamera)
        var next = calls.sorted { $0.said < $1.said }[...]
        for line in lines {
            var f = line.features
            f.hostTime = line.t
            while let c = next.first, c.said <= line.t { director.pitch(at: c.t); next.removeFirst() }
            for d in director.process(f) { collector.add(d) }
        }
        return (collector.switches, director.judged)
    }

    /// calls: one folder per reading of the clips; the scores are their average.
    static func run(run: URL, calls folders: [URL], truth: URL, model: URL, cut: Double?, details: Bool, out: URL?) throws {
        let json = try Data(contentsOf: model), decoder = JSONDecoder()
        struct Sum { var caught: [String: Double] = [:], wrong = 0.0, delays: [Double] = [], backs: [Double] = [] }
        var sums = ["by pitch": Sum(), "today": Sum()], all: [String: Int] = [:], table: [String] = []
        let names = try FileManager.default.contentsOfDirectory(atPath: truth.path).filter { $0.hasSuffix(".json") }.sorted()
        for file in names {
            let marks = try decoder.decode(Score.Truth.self, from: Data(contentsOf: truth.appendingPathComponent(file)))
            guard marks.complete, let text = try? String(contentsOf: run.appendingPathComponent(marks.clip + "/analysis.jsonl"), encoding: .utf8) else { continue }
            let lines = try Self.lines(text)
            for p in marks.plays where p.wanted { all[p.kind, default: 0] += 1 }
            var judge = try PlayJudge(json: json, clip: marks.clip)
            if let cut { judge.cut = cut }
            var row = marks.clip.padding(toLength: 5, withPad: " ", startingAt: 0)
            for who in ["by pitch", "today"] {
                var caught = 0.0, wrong = 0.0
                let readings = who == "today" ? [nil] : folders.map { Optional($0) }
                for folder in readings {
                    var said: [(t: Double, said: Double)] = []
                    if let folder {
                        said = try decoder.decode(Calls.self, from: Data(contentsOf: folder.appendingPathComponent(marks.clip + ".json"))).calls.map { ($0.t, $0.t + $0.late) }
                    }
                    // What the new director's own analysis saw in that reading, if it was kept; otherwise the old one's.
                    var switches: [SwitchEvent], judged: [(t: Double, chance: Double)] = []
                    if let folder {
                        let kept = field(folder.appendingPathComponent(marks.clip + ".json").path)
                        let own = FileManager.default.fileExists(atPath: kept) ? try Self.lines(String(contentsOfFile: kept, encoding: .utf8)) : lines
                        (switches, judged) = byPitch(own, calls: said, judge: judge)
                    } else {
                        switches = today(lines)
                    }
                    let r = Score.score(switches: switches.map { Score.Switch(t: $0.t, camera: $0.camera.rawValue, reason: $0.reason) }, truth: marks)
                    let share = 1 / Double(readings.count)
                    for d in r.details where d.cutDelay != nil {
                        sums[who]!.caught[d.kind, default: 0] += share
                        if d.kind != "pickoff" { caught += share; sums[who]!.delays.append(d.cutDelay!) }
                        if let b = d.returnDelay, d.kind != "pickoff" { sums[who]!.backs.append(b) }
                    }
                    wrong += Double(r.falseCuts.count) * share
                    if details {
                        print("\(who), \(folder?.lastPathComponent ?? "")\n" + Score.describe(r))
                        for j in judged where j.chance > 0.15 { print(String(format: "    pitch %.1f: %.2f", j.t, j.chance)) }
                        for s in switches { print("    \(s.camera.rawValue) " + String(format: "%.1f (known %.1f) ", s.t, s.detectedAt) + s.reason) }
                    }
                    if let out, let folder {
                        let e = JSONEncoder()
                        e.outputFormatting = .prettyPrinted
                        let to = out.appendingPathComponent(folder.lastPathComponent)
                        try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
                        try e.encode(switches).write(to: to.appendingPathComponent(marks.clip + ".json"))
                    }
                }
                sums[who]!.wrong += wrong
                row += "  | \(who) " + String(format: "%4.1f of %d, %4.1f false", caught, marks.plays.filter { $0.wanted && $0.kind != "pickoff" }.count, wrong)
            }
            table.append(row)
        }
        print(table.joined(separator: "\n"))
        for who in ["by pitch", "today"] {
            let s = sums[who]!
            func middle(_ v: [Double], _ q: Double) -> Double { v.isEmpty ? 0 : v.sorted()[Int(Double(v.count - 1) * q)] }
            print("\(who): " + ["inPlay", "steal", "wildPitch", "pickoff"].map { "\($0) " + String(format: "%.1f of %d", s.caught[$0] ?? 0, all[$0] ?? 0) }.joined(separator: ", ")
                  + String(format: ", %.1f false cuts", s.wrong))
            print(String(format: "  the cut, after the play's marked start: median %+.1f s, 9 in 10 within %+.1f; back to zoom, after its end: median %+.1f s, 1 in 10 before %+.1f, 1 in 10 after %+.1f",
                         middle(s.delays, 0.5), middle(s.delays, 0.9), middle(s.backs, 0.5), middle(s.backs, 0.1), middle(s.backs, 0.9)))
        }
    }
}
