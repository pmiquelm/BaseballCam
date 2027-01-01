import Accelerate
import Foundation

/// The small network that watches the mound and the plate: two little pictures, 15 times a second, become 64 numbers each, and a second
/// part looks at 3.2 s of those and says at each step how much a pitch seems to reach the plate. Trained in the lab (Metal), run here with
/// Accelerate: about 3 million multiplications a picture, so the processor does it in well under a millisecond.
final class PitchNet {
    static let rate = 15.0, steps = 48
    /// Steps it sees after the one it judges.
    static let ahead = 24

    struct Stream { var w: Int, h: Int }
    let streams: [Stream]
    private struct Conv { var k: (h: Int, w: Int), i: Int, o: Int, stride: Int, dilation: Int, w: [Float] }
    private struct Norm { var a: [Float], b: [Float] }
    private struct Eye { var convs: [(Conv, Norm)], dense: [Float], bias: [Float], norm: Norm, from: Int }
    private var eyes: [Eye] = []
    private let mix: Conv
    private var blocks: [(Conv, Norm, Conv)] = []
    private let last: (Norm, Conv, Float)
    /// Another one that watches the same pictures: what counts is their average.
    var second: PitchNet?
    private let width: Int

    /// halves: as kept for the app, in half precision.
    convenience init?(halves data: Data) {
        var v = [Float](repeating: 0, count: data.count / 2)
        let done = data.withUnsafeBytes { from in
            v.withUnsafeMutableBytes { to -> vImage_Error in
                let n = vImagePixelCount(data.count / 2)
                var a = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: from.baseAddress!), height: 1, width: n, rowBytes: data.count)
                var b = vImage_Buffer(data: to.baseAddress!, height: 1, width: n, rowBytes: data.count * 2)
                return vImageConvert_Planar16FtoPlanarF(&a, &b, 0)
            }
        }
        guard done == kvImageNoError else { return nil }
        self.init(v.withUnsafeBufferPointer { Data(buffer: $0) })
    }

    /// The numbers in the order they were learned.
    init?(_ data: Data, streams: [Stream] = [Stream(w: 80, h: 64), Stream(w: 72, h: 72)], base: Int = 12, width: Int = 64, dilations: [Int] = [1, 2, 4, 4]) {
        let v = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        var at = 0
        func take(_ n: Int) -> [Float] { defer { at += n }; return at + n <= v.count ? Array(v[at..<at + n]) : [Float](repeating: 0, count: n) }
        func conv(_ i: Int, _ o: Int, _ h: Int, _ w: Int, _ s: Int, _ d: Int = 1) -> Conv { Conv(k: (h, w), i: i, o: o, stride: s, dilation: d, w: take(h * w * i * o)) }
        func norm(_ n: Int) -> Norm { Norm(a: take(n).map { $0 + 1 }, b: take(n)) }
        for s in streams {
            var i = 2, h = s.h, w = s.w, convs: [(Conv, Norm)] = []
            for (o, k) in [(base, 5), (base * 2, 3), (base * 4, 3), (base * 4, 3)] {
                let c = conv(i, o, k, k, 2)
                convs.append((c, norm(o)))
                i = o; h = (h + 1) / 2; w = (w + 1) / 2
            }
            let n = h * w * i, dense = take(n * width), bias = take(width)
            eyes.append(Eye(convs: convs, dense: dense, bias: bias, norm: norm(width), from: n))
        }
        mix = conv(width * streams.count, width, 1, 1, 1)
        for d in dilations { let a = conv(width, width, 1, 5, 1, d), n = norm(width); blocks.append((a, n, conv(width, width, 1, 1, 1))) }
        let n = norm(width), c = conv(width, 1, 1, 1, 1)
        last = (n, c, take(1)[0])
        self.streams = streams
        self.width = width
        guard at == v.count else { return nil }
    }

    /// x: h x w x channels, what the network was given, to 64 numbers.
    func see(_ s: Int, _ x: [Float]) -> [Float] {
        let e = eyes[s]
        var y = x, h = streams[s].h, w = streams[s].w
        for (c, n) in e.convs {
            y = Self.apply(c, y, &h, &w)
            Self.apply(n, &y, rows: 1)
            Self.relu(&y)
        }
        var out = e.bias
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, 1, Int32(width), Int32(e.from), 1, y, Int32(e.from), e.dense, Int32(width), 1, &out, Int32(width))
        Self.apply(e.norm, &out, rows: 1)
        Self.relu(&out)
        return out
    }

    /// x: steps x (64 a stream), to one number a step.
    func judge(_ x: [Float]) -> [Float] {
        var h = 1, t = x.count / (width * streams.count)
        var z = Self.apply(mix, x, &h, &t)
        for (a, n, b) in blocks {
            var y = Self.apply(a, z, &h, &t)
            Self.apply(n, &y, rows: t)
            Self.relu(&y)
            y = Self.apply(b, y, &h, &t)
            vDSP_vadd(z, 1, y, 1, &z, 1, vDSP_Length(z.count))
        }
        Self.apply(last.0, &z, rows: t)
        Self.relu(&z)
        return Self.apply(last.1, z, &h, &t).map { $0 + last.2 }
    }

    private static func relu(_ y: inout [Float]) {
        var zero: Float = 0
        let n = vDSP_Length(y.count)
        y.withUnsafeMutableBufferPointer { p in vDSP_vthres(p.baseAddress!, 1, &zero, p.baseAddress!, 1, n) }
    }

    /// Each row (or the whole picture) to mean 0 and spread 1, then each channel scaled and shifted.
    private static func apply(_ n: Norm, _ y: inout [Float], rows: Int) {
        let c = n.a.count, len = y.count / rows
        y.withUnsafeMutableBufferPointer { p in
            for r in 0..<rows {
                let q = p.baseAddress! + r * len
                var m: Float = 0, s: Float = 0
                vDSP_meanv(q, 1, &m, vDSP_Length(len))
                vDSP_measqv(q, 1, &s, vDSP_Length(len))
                let k = 1 / (max(0, s - m * m) + 1e-3).squareRoot()
                for i in stride(from: 0, to: len, by: c) { for j in 0..<c { q[i + j] = (q[i + j] - m) * k * n.a[j] + n.b[j] } }
            }
        }
    }

    private static func apply(_ c: Conv, _ x: [Float], _ h: inout Int, _ w: inout Int) -> [Float] {
        let oh = (h + c.stride - 1) / c.stride, ow = (w + c.stride - 1) / c.stride, n = c.k.h * c.k.w * c.i
        var out = [Float](repeating: 0, count: oh * ow * c.o)
        func run(_ a: UnsafePointer<Float>) {
            cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, Int32(oh * ow), Int32(c.o), Int32(n), 1, a, Int32(n), c.w, Int32(c.o), 0, &out, Int32(c.o))
        }
        if c.k.h == 1, c.k.w == 1 { run(x) } else {
            // As TensorFlow's "same": the odd pixel of the border is at the end. Dilation is along the width only.
            let top = max(0, (oh - 1) * c.stride + c.k.h - h) / 2, left = max(0, (ow - 1) * c.stride + (c.k.w - 1) * c.dilation + 1 - w) / 2
            var a = [Float](repeating: 0, count: oh * ow * n)
            a.withUnsafeMutableBufferPointer { a in x.withUnsafeBufferPointer { x in
                for y in 0..<oh { for xx in 0..<ow {
                    let to = a.baseAddress! + (y * ow + xx) * n
                    for ky in 0..<c.k.h {
                        let sy = y * c.stride - top + ky
                        guard sy >= 0, sy < h else { continue }
                        for kx in 0..<c.k.w {
                            let sx = xx * c.stride - left + kx * c.dilation
                            guard sx >= 0, sx < w else { continue }
                            (to + (ky * c.k.w + kx) * c.i).update(from: x.baseAddress! + (sy * w + sx) * c.i, count: c.i)
                        }
                    }
                } }
            } }
            run(a)
        }
        h = oh; w = ow
        return out
    }
}

/// PitchNet over a game: pictures in, how much each moment looks like a pitch reaching the plate out, 2 s later.
final class PitchWatch {
    private let net: PitchNet
    private var before: [[UInt8]] = [], seen = 0
    private var sums: [(x: Double, y: Double, n: Double)]
    private var other: [[Float]] = []
    private var rows: [[Float]] = []                    // the last 48 steps, 64 numbers a stream
    /// One number a step; the first is for step 0.
    private(set) var curve: [Float] = []

    init(_ net: PitchNet) { self.net = net; sums = net.streams.map { _ in (0, 0, 0) } }

    /// The next step's pictures, one a stream.
    func add(_ pictures: [[UInt8]]) {
        var row: [Float] = [], also: [Float] = []
        for (s, p) in pictures.enumerated() {
            // The brightness so far, from a sample of each picture.
            for i in stride(from: (seen * 37) % 61, to: p.count, by: 61) { let v = Double(p[i]); sums[s].x += v; sums[s].y += v * v; sums[s].n += 1 }
            let m = sums[s].x / sums[s].n, mean = Float(m), k = 1 / Float(max(4, max(0, sums[s].y / sums[s].n - m * m).squareRoot()))
            let old = seen > 0 ? before[s] : p
            var x = [Float](repeating: 0, count: 2 * p.count)
            for i in 0..<p.count { x[2 * i] = (Float(p[i]) - mean) * k; x[2 * i + 1] = (Float(p[i]) - Float(old[i])) * k * 2 }
            row += net.see(s, x)
            if let o = net.second { also += o.see(s, x) }
        }
        before = pictures
        if rows.isEmpty { rows = [[Float]](repeating: row, count: PitchNet.steps) } else { rows.removeFirst(); rows.append(row) }
        if net.second != nil { if other.isEmpty { other = [[Float]](repeating: also, count: PitchNet.steps) } else { other.removeFirst(); other.append(also) } }
        seen += 1
        if seen % 3 == 0 {
            var v = net.judge(rows.flatMap { $0 })
            if let o = net.second { v = zip(v, o.judge(other.flatMap { $0 })).map { ($0 + $1) / 2 } }
            let at = PitchNet.steps - 1 - PitchNet.ahead
            for j in at - 2...at where seen - PitchNet.steps + j >= 0 { curve.append(v[j]) }
        }
    }
}
