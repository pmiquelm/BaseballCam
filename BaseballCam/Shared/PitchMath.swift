import Foundation

// The arithmetic of the pitch detector, ported from Tools/Bench/signals.py so that the app gives the Python lab's numbers:
// the same random draws, the same order of sums. `directorlab calls` checks it against the lab.

/// Python's random.Random(seed): the learning's order comes from it, so another generator would learn other weights.
struct PythonRandom {
    private var mt = [UInt32](repeating: 0, count: 624)
    private var at = 624

    init(_ seed: Int) {
        var key: [UInt32] = [], s = UInt64(seed.magnitude)
        repeat { key.append(UInt32(truncatingIfNeeded: s)); s >>= 32 } while s > 0
        mt[0] = 19650218
        for i in 1..<624 { mt[i] = 1812433253 &* (mt[i - 1] ^ (mt[i - 1] >> 30)) &+ UInt32(i) }
        var i = 1, j = 0
        for _ in 0..<max(624, key.count) {
            mt[i] = (mt[i] ^ ((mt[i - 1] ^ (mt[i - 1] >> 30)) &* 1664525)) &+ key[j] &+ UInt32(j)
            i += 1; j += 1
            if i >= 624 { mt[0] = mt[623]; i = 1 }
            if j >= key.count { j = 0 }
        }
        for _ in 0..<623 {
            mt[i] = (mt[i] ^ ((mt[i - 1] ^ (mt[i - 1] >> 30)) &* 1566083941)) &- UInt32(i)
            i += 1
            if i >= 624 { mt[0] = mt[623]; i = 1 }
        }
        mt[0] = 0x8000_0000
    }

    private mutating func next() -> UInt32 {
        if at >= 624 {
            for k in 0..<624 {
                let y = (mt[k] & 0x8000_0000) | (mt[(k + 1) % 624] & 0x7fff_ffff)
                mt[k] = mt[(k + 397) % 624] ^ (y >> 1) ^ (y & 1 == 0 ? 0 : 0x9908_b0df)
            }
            at = 0
        }
        var y = mt[at]
        at += 1
        y ^= y >> 11
        y ^= (y << 7) & 0x9d2c_5680
        y ^= (y << 15) & 0xefc6_0000
        return y ^ (y >> 18)
    }

    /// random()
    mutating func unit() -> Double {
        let a = next() >> 5, b = next() >> 6
        return (Double(a) * 67108864 + Double(b)) / 9007199254740992
    }

    mutating func uniform(_ a: Double, _ b: Double) -> Double { a + (b - a) * unit() }

    /// A whole number from 0 to n - 1 (n below 2^32).
    mutating func below(_ n: Int) -> Int {
        let bits = Int.bitWidth - n.leadingZeroBitCount
        var r = Int(next() >> UInt32(32 - bits))
        while r >= n { r = Int(next() >> UInt32(32 - bits)) }
        return r
    }

    mutating func shuffle<T>(_ v: inout [T]) {
        for i in stride(from: v.count - 1, to: 0, by: -1) { v.swapAt(i, below(i + 1)) }
    }
}

enum PitchMath {
    /// Python's round(v, digits): halves are decided by the number's exact value.
    static func round(_ v: Double, _ digits: Int) -> Double {
        let p = [1.0, 10, 100, 1000, 10000][digits], x = v * p
        if abs(abs(x - x.rounded(.down)) - 0.5) > 1e-6 { return x.rounded() / p }
        return Double(String(format: "%.\(digits)f", v)) ?? x.rounded() / p
    }

    static func median(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.sorted()[v.count / 2] }

    static func sigmoid(_ z: Double) -> Double { 1 / (1 + exp(-max(-30, min(30, z)))) }

    static func spread(_ v: [Double]) -> Double {
        let m = v.reduce(0, +) / Double(v.count)
        var s = 0.0
        for x in v { s += (x - m) * (x - m) }
        s = (s / Double(v.count)).squareRoot()
        return s == 0 ? 1 : s
    }

    /// The first place in sorted v whose value is not below x, or (after: true) is above it.
    static func place<T>(_ x: Double, in v: [T], after: Bool = false, _ value: (T) -> Double) -> Int {
        var lo = 0, hi = v.count
        while lo < hi {
            let m = (lo + hi) / 2, u = value(v[m])
            if u < x || (after && u == x) { lo = m + 1 } else { hi = m }
        }
        return lo
    }

    static func place(_ x: Double, in v: [Double], after: Bool = false) -> Int { place(x, in: v, after: after) { $0 } }

    /// The indices of v from the highest score down; equal ones keep their order.
    static func best(_ v: [Double]) -> [Int] {
        v.indices.sorted { v[$0] != v[$1] ? v[$0] > v[$1] : $0 < $1 }
    }

    /// Gauss-Jordan on an augmented matrix, or nil if singular.
    static func solve(_ m: [[Double]]) -> [Double]? {
        var a = m
        let k = a.count
        for i in 0..<k {
            var p = i
            for r in i..<k where abs(a[r][i]) > abs(a[p][i]) { p = r }
            a.swapAt(i, p)
            if abs(a[i][i]) < 1e-18 { return nil }
            for r in 0..<k where r != i {
                let f = a[r][i] / a[i][i]
                for c in a[r].indices { a[r][c] -= f * a[i][c] }
            }
        }
        return (0..<k).map { a[$0][k] / a[$0][$0] }
    }

    /// Least squares a + b u + c u^2 with u from the mean time, and its rms error.
    static func parabola(_ ts: [Double], _ vs: [Double]) -> (a: Double, b: Double, c: Double, error: Double)? {
        let n = Double(ts.count), m = ts.reduce(0, +) / n, u = ts.map { $0 - m }
        var s = [Double](repeating: 0, count: 5), r = [Double](repeating: 0, count: 3)
        for (x, v) in zip(u, vs) {
            var p = 1.0
            for k in 0..<5 { s[k] += p; if k < 3 { r[k] += v * p }; p *= x }
        }
        let rows: [[Double]] = [[s[0], s[1], s[2], r[0]], [s[1], s[2], s[3], r[1]], [s[2], s[3], s[4], r[2]]]
        guard let c = solve(rows) else { return nil }
        var e = 0.0
        for (x, v) in zip(u, vs) {
            let d: Double = c[0] + c[1] * x + c[2] * x * x - v
            e += d * d
        }
        return (c[0], c[1], c[2], (e / n).squareRoot())
    }
}

/// A logistic regression: how much something looks like a pitch.
struct PitchModel {
    var w: [Double]
    var b: Double

    func score(_ x: [Double]) -> Double {
        precondition(x.count == w.count)
        var s = 0.0
        w.withUnsafeBufferPointer { w in x.withUnsafeBufferPointer { x in for i in 0..<w.count { s += w[i] * x[i] } } }
        return s + b
    }

    static func average(_ m: [PitchModel]) -> PitchModel {
        let n = Double(m.count)
        var out = PitchModel(w: [Double](repeating: 0, count: m[0].w.count), b: 0)
        for x in m {
            for i in out.w.indices { out.w[i] += x.w[i] }
            out.b += x.b
        }
        return PitchModel(w: out.w.map { $0 / n }, b: out.b / n)
    }

    struct Row { var x: [Double]; var y: Double; var weight: Double }

    static let orders = 6

    /// Learned once per order of the examples, and averaged.
    static func fit(_ rows: [Row], l2: Double, epochs: Int) -> PitchModel {
        average((0..<orders).map { fit(rows, l2: l2, epochs: epochs, seed: 1 + $0) })
    }

    /// Averaged stochastic gradient descent on standardised features.
    static func fit(_ rows: [Row], l2: Double, epochs: Int, rate: Double = 0.05, seed: Int) -> PitchModel {
        let n = rows.count, k = rows[0].x.count
        var mean = [Double](repeating: 0, count: k), sd = mean
        for r in rows { for j in 0..<k { mean[j] += r.x[j] } }
        for j in 0..<k { mean[j] /= Double(n) }
        for r in rows { for j in 0..<k { let d = r.x[j] - mean[j]; sd[j] += d * d } }
        for j in 0..<k { sd[j] = (sd[j] / Double(n)).squareRoot(); if sd[j] == 0 { sd[j] = 1 } }
        var data = [Double](repeating: 0, count: n * k)
        for (i, r) in rows.enumerated() { for j in 0..<k { data[i * k + j] = (r.x[j] - mean[j]) / sd[j] } }
        var rnd = PythonRandom(seed), order = Array(0..<n)
        var u = [Double](repeating: 0, count: k), scale = 1.0, b = 0.0, aw = u, ab = 0.0, count = 0.0
        data.withUnsafeBufferPointer { data in
            for e in 0..<epochs {
                rnd.shuffle(&order)
                let lr = rate / (1 + 0.15 * Double(e))
                u.withUnsafeMutableBufferPointer { u in
                    for i in order {
                        let x = data.baseAddress! + i * k, c = rows[i].weight
                        var z = 0.0
                        for j in 0..<k { z += u[j] * x[j] }
                        let g = lr * c * (PitchMath.sigmoid(scale * z + b) - rows[i].y)
                        scale *= 1 - lr * l2
                        let f = g / scale
                        for j in 0..<k { u[j] -= f * x[j] }
                        b -= g
                    }
                }
                if e >= epochs / 2 {
                    for j in 0..<k { aw[j] += scale * u[j] }
                    ab += b
                    count += 1
                }
            }
        }
        var out = PitchModel(w: aw, b: 0), rest = 0.0
        for j in 0..<k { out.w[j] = aw[j] / count / sd[j]; rest += out.w[j] * mean[j] }
        out.b = ab / count - rest
        return out
    }

    /// Half this model, half the clip's own, the latter brought to this one's scale over xs.
    func blended(with own: PitchModel, over xs: [[Double]]) -> PitchModel {
        let a: [Double] = xs.map(score), c: [Double] = xs.map(own.score), n = Double(xs.count)
        let k: Double = PitchMath.spread(a) / PitchMath.spread(c)
        let shift: Double = a.reduce(0, +) / n - k * c.reduce(0, +) / n
        var out = self
        for i in w.indices { out.w[i] = (w[i] + k * own.w[i]) / 2 }
        out.b = (b + k * own.b + shift) / 2
        return out
    }
}
