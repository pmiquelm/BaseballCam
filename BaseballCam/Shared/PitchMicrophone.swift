import Foundation

/// Turns mono sound of any rate into what PitchEars listens to: 16 kHz samples, and every 10 ms the loudness between
/// 1 and 6 kHz. The same numbers as the lab's `ffmpeg -af highpass=f=1000,highpass=f=1000,lowpass=f=6000 -ar 16000`.
struct PitchMicrophone {
    private struct Filter {
        let b0: Double, b1: Double, b2: Double, a1: Double, a2: Double
        var z1 = 0.0, z2 = 0.0

        init(_ frequency: Double, high: Bool, rate: Double) {
            let w = 2 * Double.pi * min(frequency / rate, 0.499), c = cos(w), alpha = sin(w) / (2 * 0.707), a0 = 1 + alpha
            let k: Double = (high ? 1 + c : 1 - c) / a0
            b0 = k / 2; b1 = high ? -k : k; b2 = k / 2
            a1 = -2 * c / a0; a2 = (1 - alpha) / a0
        }

        mutating func pass(_ x: Double) -> Double {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }
    }

    let rate: Double
    private var filters: [Filter]
    private let up: Int, down: Int, half: Int           // 16000 / rate = up / down; samples to either side of a new one
    private let taps: [[Double]]                        // for each place between two samples
    private var raw: [Double], band: [Double]
    private var first: Int                              // the number of raw[0]
    private var made = 0                                // 16 kHz samples made
    private var pcm: [Int16] = [], sum = 0.0

    init(rate: Double) {
        self.rate = rate
        filters = [Filter(1000, high: true, rate: rate), Filter(1000, high: true, rate: rate), Filter(6000, high: false, rate: rate)]
        var a = Int(rate.rounded()), b = 16000
        while b != 0 { (a, b) = (b, a % b) }
        up = 16000 / a; down = Int(rate.rounded()) / a
        let wide = max(1, rate / 16000), cut = 0.97 / wide
        half = Int((16 * wide).rounded(.up))
        let up = self.up, half = self.half
        func bessel(_ x: Double) -> Double {
            var s = 1.0, t = 1.0, k = 1.0
            while t > 1e-12 * s { t *= x / (2 * k) * (x / (2 * k)); s += t; k += 1 }
            return s
        }
        taps = (0..<up).map { p in
            var w: [Double] = (1 - half...half).map { i in
                let d = Double(i) - Double(p) / Double(up), r = d / Double(half), x = Double.pi * d * cut
                let window: Double = abs(r) >= 1 ? 0 : bessel(9 * (1 - r * r).squareRoot())
                return (abs(x) < 1e-9 ? 1 : sin(x) / x) * window
            }
            let total = w.reduce(0, +)
            for i in w.indices { w[i] /= total }
            return w
        }
        raw = [Double](repeating: 0, count: half); band = raw
        first = -half
    }

    /// Samples from -1 to 1. Gives whole 10 ms at a time.
    mutating func feed(_ samples: [Float]) -> (samples: [Int16], loudness: [Float]) {
        for x in samples {
            raw.append(Double(x))
            var y = Double(x)
            for i in filters.indices { y = filters[i].pass(y) }
            band.append(y)
        }
        var out: [Int16] = [], loud: [Float] = []
        func level(_ x: Double) -> Double { max(-32768, min(32767, (x * 32768).rounded(.toNearestOrEven))) }
        while true {
            let at = made * down / up, start = at + 1 - half - first
            guard start + 2 * half <= raw.count else { break }
            var a = 0.0, b = 0.0
            for (i, w) in taps[made * down % up].enumerated() { a += w * raw[start + i]; b += w * band[start + i] }
            pcm.append(Int16(level(a)))
            sum += level(b) * level(b)
            made += 1
            if pcm.count == 160 {
                loud.append(Float(20 * log10((sum / 160).squareRoot().rounded(.down) + 1)))
                out += pcm
                pcm.removeAll(keepingCapacity: true)
                sum = 0
            }
        }
        let gone = made * down / up + 1 - half - first
        if gone > 0 { raw.removeFirst(gone); band.removeFirst(gone); first += gone }
        return (out, loud)
    }
}
