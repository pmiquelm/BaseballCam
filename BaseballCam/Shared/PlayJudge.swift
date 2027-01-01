import Foundation

/// Says how likely a pitch led to a play that needs the wide shot, from how people move in the 2.5 s after the ball reached the
/// plate. Learned from the marked clips by Tools/Bench/plays.py, whose `describe` must stay the same as the one here.
struct PlayJudge {
    /// Seconds looked at after the ball reached the plate, and before it for comparison.
    static let after = 2.5, before = 3.0
    /// The same, for a frame's time that was rounded.
    private static let slack = 1e-6

    struct Model: Codable { var weights: [Double]; var bias: Double }
    struct File: Codable { var cut: Double; var models: [String: Model] }

    let model: Model
    /// Open wide from this chance on.
    var cut: Double

    /// clip: a marked clip's name gets the model that never saw it.
    init(json: Data, clip: String? = nil) throws {
        let f = try JSONDecoder().decode(File.self, from: json)
        guard let m = f.models[clip ?? "all"] ?? f.models["all"] else { throw CocoaError(.coderValueNotFound) }
        model = m
        cut = f.cut
    }

    /// nil: nothing was analysed then. frames: in order, at least from 3 s before the pitch to 2.5 s after it.
    func chance(_ frames: [FrameFeatures], pitch t: Double) -> Double? {
        guard let x = Self.describe(frames, pitch: t), x.count == model.weights.count else { return nil }
        return 1 / (1 + exp(-zip(x, model.weights).reduce(model.bias) { $0 + $1.0 * $1.1 }))
    }

    static func describe(_ frames: [FrameFeatures], pitch t: Double) -> [Double]? {
        func part(_ a: Double, _ b: Double) -> [FrameFeatures] { frames.filter { $0.hostTime - t >= a - slack && $0.hostTime - t < b - slack } }
        func mean(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.reduce(0, +) / Double(v.count) }
        func active(_ v: [FrameFeatures]) -> Double { mean(v.map(\.wideActiveFraction)) }
        func motion(_ v: [FrameFeatures]) -> Double { mean(v.map(\.wideMotion)) }
        func speed(_ v: [FrameFeatures]) -> Double {       // the fastest person, in all but the wildest fifth of the frames
            let s = v.map(\.maxPersonSpeed).sorted(), x = Double(s.count - 1) * 0.8, i = Int(x)
            return min(5, s[i] + (s[min(i + 1, s.count - 1)] - s[i]) * (x - Double(i)))
        }
        func share(_ v: [FrameFeatures], _ k: (SceneFeatures) -> Bool?) -> Double { mean(v.map { $0.scene.flatMap(k) == true ? 1 : 0 }) }
        func top(_ v: [FrameFeatures], _ k: (SceneFeatures) -> Double?) -> Double { min(4, v.map { $0.scene.flatMap(k) ?? 0 }.max() ?? 0) }

        let past = part(-before, -0.5), next = part(0, after)
        guard !past.isEmpty, let last = next.last else { return nil }
        var end = part(after - 0.5, after)
        if end.isEmpty { end = [last] }
        let a0 = active(past) + 0.004, m0 = motion(past) + 0.001
        var x: [Double] = [], moving = active(past)
        for k in 0..<5 {
            let p = part(Double(k) * 0.5, Double(k) * 0.5 + 0.5)
            if !p.isEmpty { moving = active(p) }
            x.append(log((moving + 0.002) / a0))
        }
        x += [log((motion(next) + 0.0005) / m0), log((motion(end) + 0.0005) / m0)]
        x += [speed(next), speed(past), min(3, mean(next.map { Double($0.movers) }))]
        x += [share(end, \.batterAtPlate) - share(past, \.batterAtPlate), share(end, \.pitcherOnMound) - share(past, \.pitcherOnMound)]
        x += [top(next, \.batterSpeed), top(next, \.pitcherSpeed)]
        return x
    }
}
