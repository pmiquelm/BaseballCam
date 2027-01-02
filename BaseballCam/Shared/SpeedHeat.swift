import Foundation

// When the phone got hot in a speed test, what the app lowered then, and if the work slowed down. Read from the samples taken every 5 s, so it
// also works for results of older builds.

extension SpeedResult {
    /// Something that changed between two samples.
    struct HeatEvent: Equatable {
        /// Seconds since the test started.
        var t: Double
        var what: String
    }

    private static func heatName(_ level: Int) -> String { heatNames[min(3, max(0, level))] }

    /// Every change of heat, and everything that was lowered or restored, in order of time.
    var heatEvents: [HeatEvent] {
        zip(samples, samples.dropFirst()).flatMap { a, b -> [HeatEvent] in
            var out: [HeatEvent] = []
            // While filming a sample is due every 5 s, whatever the detector does.
            if kind == "filming", b.t - a.t > 8 { out.append(.init(t: a.t, what: String(format: "the app stood still for up to %.0f s", b.t - a.t))) }
            if let n = b.memoryWarnings, n > 0 { out.append(.init(t: b.t, what: "iOS asked for memory back")) }
            if a.heat != b.heat { out.append(.init(t: b.t, what: "phone \(SpeedResult.heatName(b.heat))")) }
            if let x = a.cameraHeat, let y = b.cameraHeat, x != y { out.append(.init(t: b.t, what: "cameras \(SpeedResult.heatName(y))")) }
            let before = a.savings ?? [], after = b.savings ?? []
            out += after.filter { !before.contains($0) }.map { .init(t: b.t, what: "lowered: \($0)") }
            out += before.filter { !after.contains($0) }.map { .init(t: b.t, what: "restored: \($0)") }
            return out
        }
    }

    /// A stretch of the test.
    struct HeatRow {
        var from: Double
        /// The worst in it.
        var heat: Int, cameraHeat: Int?
        /// At its end.
        var battery: Double?
        var cores: Double, inTime: Double?, speed: Double?, lost: Int
        /// Seconds of the clip.
        var played: Double?
        var took: [SpeedStage: Double]          // ms each time, on average
    }

    /// The test in stretches of so many seconds. A sample tells about the time since the one before.
    func heatRows(every width: Double) -> [HeatRow] {
        var groups: [[Sample]] = [], begins: [Double] = []
        for (a, b) in zip(samples, samples.dropFirst()) {
            // A timer's tick may come a little early.
            let from = ((a.t + 1) / width).rounded(.down) * width
            if begins.last != from { begins.append(from); groups.append([]) }
            groups[groups.count - 1].append(b)
        }
        func mean(_ x: [Double]) -> Double? { x.isEmpty ? nil : x.reduce(0, +) / Double(x.count) }
        return zip(begins, groups).map { from, g in
            var sums: [SpeedStage: (n: Int, ms: Double)] = [:]
            for x in g.flatMap({ $0.took ?? [] }) { sums[x.stage, default: (0, 0)].n += x.count; sums[x.stage]!.ms += x.ms }
            return HeatRow(from: from, heat: g.map(\.heat).max() ?? 0, cameraHeat: g.compactMap(\.cameraHeat).max(), battery: g.last?.battery,
                           cores: mean(g.map(\.cores)) ?? 0, inTime: mean(g.compactMap(\.inTime)), speed: mean(g.compactMap(\.speed)),
                           lost: g.reduce(0) { $0 + ($1.lost ?? 0) }, played: g.contains { $0.played != nil } ? g.reduce(0) { $0 + ($1.played ?? 0) } : nil, took: sums.compactMapValues { $0.n > 0 ? $0.ms / Double($0.n) : nil })
        }
    }

    /// Why the cameras lost frames, most first.
    var lostWhy: String {
        var n: [String: Int] = [:]
        for s in samples { for (k, v) in s.lostWhy ?? [:] { n[k, default: 0] += v } }
        return n.isEmpty ? "" : ": " + n.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
    }

    /// For the result's text.
    var heatTimeline: [String] {
        guard let first = samples.first, let last = samples.last, samples.count > 2 else { return [] }
        func clock(_ t: Double) -> String { let n = Int(t.rounded()); return String(format: "%d:%02d", n / 60, n % 60) }
        var s = ["What happened, and when (to within 5 s):"]
        var start = "  0:00 phone \(SpeedResult.heatName(first.heat))"
        if let c = first.cameraHeat { start += ", cameras \(SpeedResult.heatName(c))" }
        if let c = first.cameras, !c.isEmpty { start += "; \(c)" }
        // A game films with two: with one the phone has much less to do.
        if let c = first.cameras, !c.isEmpty, !c.contains(",") { start += " (ONE CAMERA ONLY)" }
        if let x = first.savings, !x.isEmpty { start += "; already lowered: " + x.joined(separator: ", ") }
        s.append(start)
        let events = heatEvents
        s += events.prefix(40).map { "  \(clock($0.t)) \($0.what)" }
        if events.count > 40 { s.append("  and \(events.count - 40) more changes") }
        if !samples.contains(where: { !($0.savings ?? []).isEmpty }), kind == "filming" { s.append("  Nothing was lowered.") }
        if let c = last.cameras, !c.isEmpty, c != first.cameras { s.append("  At the end: \(c)") }

        // At most 60 lines, however long the test.
        let width = max(1, (last.t / 3600).rounded(.up)) * 60, rows = heatRows(every: width)
        let steps = [SpeedStage.pitcher, .video, .field, .director].filter { x in rows.contains { $0.took[x] != nil } }
        let names: [SpeedStage: String] = [.pitcher: "pitcher's body", .video: "video model", .field: "the field", .director: "auto director"]
        var columns = ["phone/cameras", "battery", "cores busy"]
        if rows.contains(where: { $0.inTime != nil }) { columns.append("work in time") }
        if rows.contains(where: { $0.speed != nil }) { columns.append("playback speed") }
        if kind == "filming" { columns.append("camera frames lost") }
        if rows.contains(where: { $0.played != nil }) { columns.append("seconds of the clip played") }
        if !steps.isEmpty { columns.append("ms for " + steps.map { names[$0]! }.joined(separator: " / ")) }
        let each = width > 60 ? "Every \(Int(width / 60)) minutes" : "Each minute"
        s.append(each + ": " + columns.joined(separator: ", "))
        for r in rows {
            var p = [SpeedResult.heatName(r.heat) + (r.cameraHeat.map { "/" + SpeedResult.heatName($0) } ?? "")]
            if let b = r.battery { p.append(String(format: "%.0f%%", 100 * b)) }
            p.append(String(format: "%.1f", r.cores))
            if let i = r.inTime { p.append(String(format: "%.1f%%", 100 * i)) }
            if let x = r.speed { p.append(String(format: "%.1fx", x)) }
            if kind == "filming" { p.append("\(r.lost)") }
            if let x = r.played { p.append(String(format: "%.0f s", x)) }
            if !steps.isEmpty { p.append(steps.map { x in r.took[x].map { String(format: "%.1f", $0) } ?? "-" }.joined(separator: " / ")) }
            s.append("  \(clock(r.from)) " + p.joined(separator: ", "))
        }
        return s
    }
}
