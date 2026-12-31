import CoreGraphics
import Foundation

/// `directorlab calls <folder> --models <idea_models.json>`: the live detector as the app runs it, on readings that
/// Tools/Bench/live.py saved, to check that it makes the same calls (Tools/Bench/port_check.py). No picture is read here.
///
/// The folder is a clip's of ~/DirectorLab/bench/live, with choices.json added: [[second, scan folder, region]].
enum CallsLab {
    struct Options {
        var version = PitchVersion.full
        var clip: String?
        var least: Double?
    }

    static func calls(_ folder: URL, models: URL, options: Options) throws -> (calls: [PitchCall], lessons: [(t: Double, took: Double)]) {
        struct Bad: LocalizedError { var what: String; var errorDescription: String? { "Can't read \(what)" } }
        func lines(_ url: URL) throws -> [[String: Any]] {
            try String(contentsOf: url, encoding: .utf8).split(separator: "\n").compactMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        }
        func numbers(_ v: Any?) -> [Double] { (v as? [Any])?.compactMap { ($0 as? NSNumber)?.doubleValue } ?? [] }
        func raw<T>(_ name: String, _ kind: T.Type) -> [T] {
            guard let d = try? Data(contentsOf: folder.appendingPathComponent(name)), d.count >= MemoryLayout<T>.size else { return [] }
            return d.withUnsafeBytes { b in (0..<d.count / MemoryLayout<T>.size).map { b.loadUnaligned(fromByteOffset: $0 * MemoryLayout<T>.size, as: T.self) } }
        }
        let detector = PitchDetector(version: options.version, models: try PitchModels(json: Data(contentsOf: models), version: options.version, clip: options.clip))
        if let l = options.least { detector.least = l }
        let who = try lines(folder.appendingPathComponent("analysis.jsonl"))
        let pcm = raw("sound.s16", Int16.self), env = raw("sound.env", Float.self)
        guard let choices = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("choices.json"))) as? [[Any]]
        else { throw Bad(what: "choices.json") }
        var views: [(from: Double, view: PitchView, frames: [PitchFrame], next: Int)] = try choices.map { c in
            guard c.count == 3, let t = (c[0] as? NSNumber)?.doubleValue, let path = c[1] as? String, let region = c[2] as? [String: Any] else { throw Bad(what: "choices.json") }
            var rows = try lines(folder.appendingPathComponent(path).appendingPathComponent("pitchscan.jsonl"))
            let head = rows.removeFirst(), size = numbers(head["size"])
            let m = numbers((head["regions"] as? [String: Any])?["mound"] ?? region["mound"])
            guard size.count == 2, m.count == 4, let h = (head["pitcherHeight"] as? NSNumber)?.doubleValue, let fps = (head["fps"] as? NSNumber)?.doubleValue
            else { throw Bad(what: path) }
            let v = PitchView(version: options.version, mound: CGRect(x: m[0], y: m[1], width: m[2], height: m[3]), height: h,
                              size: CGSize(width: size[0], height: size[1]), fps: fps, thirdPoses: options.version == .lite)
            return (t, v, rows.map { frame($0, numbers) }, 0)
        }
        let end = max(who.last.flatMap { ($0["t"] as? NSNumber)?.doubleValue } ?? 0, views.compactMap { $0.frames.last?.t }.max() ?? 0)
        var now = 0.0, w = 0, started = 0, heard = 0
        while now < end + 1 {
            now += 0.2
            let last = now >= end + 1
            while w < who.count, let t = (who[w]["t"] as? NSNumber)?.doubleValue, t <= now {
                let r = numbers(who[w]["r"])
                detector.add(t, umpire: r[0] > 0, batter: r[1] > 0, catcher: r[2] > 0)
                w += 1
            }
            let to = last ? env.count : min(env.count, Int(now * 100))
            if to > heard {
                detector.add(samples: Array(pcm[min(pcm.count, heard * 160)..<(last ? pcm.count : min(pcm.count, to * 160))]), loudness: Array(env[heard..<to]))
                heard = to
            }
            while started < views.count, views[started].from <= now { started += 1; feed(started - 1); detector.use(views[started - 1].view, from: views[started - 1].from) }
            for i in 0..<started { feed(i) }
            detector.step(now, last: last)
        }
        func feed(_ i: Int) {
            while views[i].next < views[i].frames.count, views[i].frames[views[i].next].t <= now {
                views[i].view.add(views[i].frames[views[i].next])
                views[i].next += 1
            }
        }
        return (detector.calls, detector.lessonTimes)
    }

    private static func frame(_ o: [String: Any], _ numbers: (Any?) -> [Double]) -> PitchFrame {
        var f = PitchFrame()
        f.t = (o["t"] as? NSNumber)?.doubleValue ?? 0
        f.global = o["g"] != nil
        let s = numbers(o["o"]), m = numbers(o["m"]), p = numbers(o["p"])
        if s.count == 2 { f.shift = (s[0], s[1]) }
        if m.count == 5 { f.mound = (m[0], m[3], m[4]) }
        if p.count == 3 { f.plate = (p[0], p[1], p[2]) }
        f.balls = (o["b"] as? [Any])?.map(numbers) ?? []
        f.quietBalls = (o["c"] as? [Any])?.map(numbers) ?? []
        if let j = o["j"] { f.pitcher = numbers(j) }
        f.bodies = (o["q"] as? [Any])?.map(numbers) ?? []
        return f
    }
}
