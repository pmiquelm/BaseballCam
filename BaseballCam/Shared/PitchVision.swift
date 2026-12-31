import CoreImage
import Foundation
import Vision

/// The pitch detector's building blocks that read pictures. Shared, so the lab's scan (PitchScan) and the app's speed
/// test (SpeedTest) run exactly the same code.
enum PitchPose {
    /// The region copied out of the frame, rather than drawn by the graphics chip. Off only to compare.
    static var direct = false

    private static func cut(_ b: CVPixelBuffer, _ r: CGRect) -> (CVPixelBuffer, CGRect)? {
        guard CVPixelBufferGetPlaneCount(b) == 2 else { return nil }
        let W = CVPixelBufferGetWidth(b), H = CVPixelBufferGetHeight(b)
        let x = max(0, Int(r.minX * CGFloat(W))) & ~1, y = max(0, Int(r.minY * CGFloat(H))) & ~1       // colour is stored for 2 x 2 pixels
        let w = (min(W, Int((r.maxX * CGFloat(W)).rounded(.up))) - x) & ~1, h = (min(H, Int((r.maxY * CGFloat(H)).rounded(.up))) - y) & ~1
        guard w >= 16, h >= 16 else { return nil }
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, CVPixelBufferGetPixelFormatType(b), [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
        guard let out = made else { return nil }
        CVPixelBufferLockBaseAddress(b, .readOnly); CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly); CVPixelBufferUnlockBaseAddress(out, []) }
        for k in 0..<2 {
            guard let from = CVPixelBufferGetBaseAddressOfPlane(b, k), let to = CVPixelBufferGetBaseAddressOfPlane(out, k) else { return nil }
            let a = CVPixelBufferGetBytesPerRowOfPlane(b, k), c = CVPixelBufferGetBytesPerRowOfPlane(out, k)
            for i in 0..<(k == 0 ? h : h / 2) { memcpy(to + i * c, from + ((k == 0 ? y : y / 2) + i) * a + x, w) }
        }
        CVBufferPropagateAttachments(b, out)
        return (out, CGRect(x: CGFloat(x) / CGFloat(W), y: CGFloat(y) / CGFloat(H), width: CGFloat(w) / CGFloat(W), height: CGFloat(h) / CGFloat(H)))
    }

    /// Asks for the Neural Engine, in the app too: left to itself Vision may start on a slower part of the chip. Where there is none, Vision chooses.
    static func request() -> VNDetectHumanBodyPoseRequest {
        let r = VNDetectHumanBodyPoseRequest()
        SpeedEngine.tie(r, to: "neural engine")
        return r
    }

    /// A frame of one's own: the camera has few, and stops when they aren't given back at once.
    static func copy(_ b: CVPixelBuffer) -> CVPixelBuffer { cut(b, CGRect(x: 0, y: 0, width: 1, height: 1))?.0 ?? b }

    /// What Vision needs to look at a region, and the region it really gets.
    static func handler(_ image: CIImage, _ region: CGRect, _ frame: CGSize, copy: Bool = true) -> (VNImageRequestHandler, CGRect)? {
        if copy, let b = image.pixelBuffer, let (part, r) = cut(b, region) { return (VNImageRequestHandler(cvPixelBuffer: part, orientation: .up, options: [:]), r) }
        let ci = CGRect(x: region.minX * frame.width, y: (1 - region.maxY) * frame.height,
                        width: region.width * frame.width, height: region.height * frame.height).integral
        guard ci.width > 0, ci.height > 0 else { return nil }
        let crop = image.cropped(to: ci).transformed(by: CGAffineTransform(translationX: -ci.minX, y: -ci.minY))
        return (VNImageRequestHandler(ciImage: crop, orientation: .up, options: [:]), region)
    }

    /// Every body Vision sees in a region: 15 joints in the frame (top-left, normalised) with confidence.
    static func bodies(_ image: CIImage, region: CGRect, frame: CGSize, request: VNDetectHumanBodyPoseRequest) -> [[Double]] {
        guard let (handler, region) = handler(image, region, frame, copy: direct) else { return [] }
        guard (try? handler.perform([request])) != nil, let results = request.results else { return [] }
        let names: [VNHumanBodyPoseObservation.JointName] = [.nose, .neck, .rightShoulder, .rightElbow, .rightWrist,
            .leftShoulder, .leftElbow, .leftWrist, .root, .rightHip, .rightKnee, .rightAnkle, .leftHip, .leftKnee, .leftAnkle]
        func joints(_ o: VNHumanBodyPoseObservation) -> [Double] {
            let pts = (try? o.recognizedPoints(.all)) ?? [:]
            var out: [Double] = []
            for n in names {
                if let p = pts[n], p.confidence > 0.1 {
                    out += [Double(region.minX) + Double(p.location.x) * Double(region.width),
                            Double(region.minY) + (1 - Double(p.location.y)) * Double(region.height), Double(p.confidence)]
                } else {
                    out += [-1, -1, 0]
                }
            }
            return out
        }
        return results.map(joints)
    }

    /// The body nearest the region's middle, as in PitchScan.
    static func nearest(_ image: CIImage, region r: CGRect, frame: CGSize, request: VNDetectHumanBodyPoseRequest) -> [Double]? {
        func far(_ j: [Double]) -> Double {
            var x = 0.0, y = 0.0, n = 0.0
            for i in 0..<15 where j[3 * i] >= 0 { x += j[3 * i]; y += j[3 * i + 1]; n += 1 }
            return n == 0 ? 9 : hypot(x / n - Double(r.midX), y / n - Double(r.midY))
        }
        return bodies(image, region: r, frame: frame, request: request).min { far($0) < far($1) }
    }
}

/// A region of the frame read as 8-bit grey, with the last three frames kept for differencing.
final class Gray {
    private(set) var region: CGRect       // top-left normalised
    private var ciRect: CGRect       // in the CIImage (bottom-left origin, pixels)
    let width: Int, height: Int
    let scale: CGFloat
    private var frames: [[UInt8]] = []
    private let home: CGRect
    private var still: [Float] = [], noise: [Float] = []   // quietBlobs: each pixel's background and usual change

    init(region: CGRect, frame: CGSize, maxWidth: CGFloat) {
        self.region = region
        home = region
        ciRect = CGRect(x: region.minX * frame.width, y: (1 - region.maxY) * frame.height,
                        width: region.width * frame.width, height: region.height * frame.height).integral
        scale = min(1, maxWidth / max(1, ciRect.width))
        width = max(8, Int((ciRect.width * scale).rounded()))
        height = max(8, Int((ciRect.height * scale).rounded()))
    }

    /// Moves the region from its first place, by whole pixels and at the same size, and forgets the earlier frames.
    func shift(_ dx: Double, _ dy: Double, frame: CGSize) {
        let r = CGRect(x: min(max(0, home.minX + dx), 1 - home.width), y: min(max(0, home.minY + dy), 1 - home.height),
                       width: home.width, height: home.height)
        region = r
        ciRect.origin = CGPoint(x: (r.minX * frame.width).rounded(), y: ((1 - r.maxY) * frame.height).rounded())
        frames = []; still = []; noise = []
    }

    /// Core Image waits for the graphics chip; off only to compare.
    static var direct = true
    private var xs: [Int32] = [], xw: [Int32] = []
    /// The same picture taken straight from the frame's grey plane: each pixel the mix of the four around its middle.
    private func readPlain(_ b: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let p = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        let W = CVPixelBufferGetWidthOfPlane(b, 0), H = CVPixelBufferGetHeightOfPlane(b, 0)
        let x0 = Int(ciRect.minX), y0 = H - Int(ciRect.maxY), s = Double(scale)
        var out = frames.count >= 3 ? frames.removeFirst() : [UInt8](repeating: 0, count: width * height)
        if scale >= 1 {
            out.withUnsafeMutableBufferPointer { o in for y in 0..<height { memcpy(o.baseAddress! + y * width, p + min(H - 1, y0 + y) * row + x0, min(width, W - x0)) } }
        } else {
            if xs.count != width {
                xs = []; xw = []
                for x in 0..<width { let u = max(0, (Double(x) + 0.5) / s - 0.5), i = Int(u); xs.append(Int32(i)); xw.append(Int32((u - Double(i)) * 128)) }
            }
            let last = min(Int(ciRect.width), W - x0) - 1
            out.withUnsafeMutableBufferPointer { o in xs.withUnsafeBufferPointer { xs in xw.withUnsafeBufferPointer { xw in
                // counted from the bottom, as the picture's own scaling was
                for y in 0..<height {
                    let v = min(max(0, Double(ciRect.height) - (Double(height - y) - 0.5) / s - 0.5), Double(ciRect.height) - 1), j = Int(v), wy = Int32((v - Double(j)) * 128)
                    let a = p + min(H - 1, y0 + j) * row + x0, c = p + min(H - 1, y0 + min(j + 1, Int(ciRect.height) - 1)) * row + x0, q = o.baseAddress! + y * width
                    for x in 0..<width {
                        let i = min(Int(xs[x]), last), k = min(i + 1, last), w = xw[x]
                        let t = Int32(a[i]) * (128 - w) + Int32(a[k]) * w, d = Int32(c[i]) * (128 - w) + Int32(c[k]) * w
                        q[x] = UInt8(truncatingIfNeeded: (t * (128 - wy) + d * wy + 8192) >> 14)
                    }
                }
            } } }
        }
        frames.append(out)
    }

    func read(_ image: CIImage, _ ctx: CIContext) {
        if Self.direct, let b = image.pixelBuffer, CVPixelBufferIsPlanar(b) { readPlain(b); return }
        var img = image.cropped(to: ciRect).transformed(by: CGAffineTransform(translationX: -ciRect.minX, y: -ciRect.minY))
        if scale < 1 { img = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
        // render(toBitmap:) writes the top row first, so row 0 is already the top of the region.
        // Core Image leaves the bitmap blank, without an error, unless its rows are padded.
        let rowBytes = (width + 15) / 16 * 16
        var padded = [UInt8](repeating: 0, count: rowBytes * height)
        padded.withUnsafeMutableBytes { p in
            ctx.render(img, toBitmap: p.baseAddress!, rowBytes: rowBytes, bounds: CGRect(x: 0, y: 0, width: width, height: height),
                       format: .L8, colorSpace: nil)
        }
        var buf = padded
        if rowBytes != width {
            buf = []
            buf.reserveCapacity(width * height)
            for y in 0..<height { buf += padded[(y * rowBytes)..<(y * rowBytes + width)] }
        }
        frames.append(buf)
        if frames.count > 3 { frames.removeFirst() }
    }

    /// [mean |change|, centroid x, centroid y (in the frame), top-half mean, bottom-half mean] against the last frame.
    func motion() -> [Double]? {
        guard frames.count >= 2 else { return nil }
        let a = frames[frames.count - 1], b = frames[frames.count - 2]
        var sum = 0, sx = 0.0, sy = 0.0, top = 0
        let half = height / 2
        for y in 0..<height {
            let row = y * width
            var rs = 0
            for x in 0..<width {
                let d = abs(Int(a[row + x]) - Int(b[row + x]))
                if d > 6 { rs += d; sx += Double(x * d) }
            }
            sum += rs; sy += Double(y * rs)
            if y < half { top += rs }
        }
        let n = Double(width * height)
        let mean = Double(sum) / n
        let cx = sum > 0 ? sx / Double(sum) / Double(width) : 0.5, cy = sum > 0 ? sy / Double(sum) / Double(height) : 0.5
        return [mean, Double(region.minX) + cx * Double(region.width), Double(region.minY) + cy * Double(region.height),
                Double(top) / (n / 2), Double(sum - top) / (n / 2)]
    }

    /// Small blobs that moved between the last three frames (changed against both earlier frames: the blob is
    /// where the object is now, not where it was). Returns up to 12, most ball-like first, and whether most of the
    /// region changed at once.
    func blobs(minArea: Int, maxArea: Int) -> ([[Double]], Bool) {
        guard frames.count == 3 else { return ([], false) }
        let c = frames[2], p1 = frames[1], p2 = frames[0]
        let n = width * height
        var diff = [UInt8](repeating: 0, count: n)
        var hist = [Int](repeating: 0, count: 256)
        for i in 0..<n {
            let d = min(abs(Int(c[i]) - Int(p1[i])), abs(Int(c[i]) - Int(p2[i])))
            diff[i] = UInt8(d); hist[d] += 1
        }
        // Threshold well above the picture's own noise (its 99th percentile), at least 20 grey levels.
        var acc = 0, p99 = 0
        for v in 0..<256 { acc += hist[v]; if acc >= n * 99 / 100 { p99 = v; break } }
        let thr = max(20, p99 + 8)
        var moving = 0
        for v in thr..<256 { moving += hist[v] }
        if moving > n / 4 { return ([], true) }
        return (label(diff, thr: thr, minArea: minArea, maxArea: maxArea, keep: 12), false)
    }

    /// Small blobs that differ from the pixel's background of the last 0.25 s by 5 times what it usually changes by (over
    /// 4 s), so a grainy picture doesn't fill the list. Up to 24, most ball-like first.
    func quietBlobs(fps: Double, minArea: Int, maxArea: Int) -> [[Double]] {
        guard let c = frames.last else { return [] }
        let n = width * height
        if still.count != n { still = c.map { Float($0) }; noise = [Float](repeating: 4, count: n); return [] }
        let fast = Float(min(1, 4 / fps)), slow = Float(min(1, 0.25 / fps))
        var diff = [UInt8](repeating: 0, count: n)
        var moving = 0
        c.withUnsafeBufferPointer { c in still.withUnsafeMutableBufferPointer { s in noise.withUnsafeMutableBufferPointer { q in
            diff.withUnsafeMutableBufferPointer { d in
                for i in 0..<n {
                    let v = Float(c[i]), e = abs(v - s[i])
                    let z = min(255, 10 * e / max(1.5, q[i]))
                    d[i] = e >= 8 ? UInt8(z) : 0
                    if d[i] >= 50 { moving += 1 }
                    s[i] += fast * (v - s[i])
                    q[i] += slow * (min(e, 40) - q[i])
                }
            }
        } } }
        if moving > n / 4 { return [] }
        return label(diff, thr: 50, minArea: minArea, maxArea: maxArea, keep: 24)
    }

    private func label(_ diff: [UInt8], thr: Int, minArea: Int, maxArea: Int, keep: Int) -> [[Double]] {
        let n = width * height
        var seen = [Bool](repeating: false, count: n)
        var out: [(score: Double, b: [Double])] = []
        var stack: [Int] = []
        for start in 0..<n where diff[start] >= thr && !seen[start] {
            seen[start] = true; stack = [start]
            var area = 0, peak = 0, sx = 0, sy = 0, x0 = Int.max, x1 = 0, y0 = Int.max, y1 = 0
            while let i = stack.popLast() {
                area += 1
                let x = i % width, y = i / width
                sx += x; sy += y; peak = max(peak, Int(diff[i]))
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
                if area > maxArea * 4 { continue }  // too big to be the ball: stop growing it
                for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                    let nx = x + dx, ny = y + dy
                    guard nx >= 0, ny >= 0, nx < width, ny < height else { continue }
                    let j = ny * width + nx
                    if !seen[j] && diff[j] >= thr { seen[j] = true; stack.append(j) }
                }
            }
            guard area >= minArea, area <= maxArea else { continue }
            let w = Double(x1 - x0 + 1), h = Double(y1 - y0 + 1)
            let fx = Double(region.minX) + (Double(sx) / Double(area) + 0.5) / Double(width) * Double(region.width)
            let fy = Double(region.minY) + (Double(sy) / Double(area) + 0.5) / Double(height) * Double(region.height)
            // A ball fills its box and has nothing else moving next to it; the edges of a uniform do neither.
            let pad = max(3, max(x1 - x0, y1 - y0) / 2 + 1)
            var ring = 0, busy = 0
            for y in max(0, y0 - pad)...min(height - 1, y1 + pad) {
                for x in max(0, x0 - pad)...min(width - 1, x1 + pad) where x < x0 || x > x1 || y < y0 || y > y1 {
                    ring += 1
                    if diff[y * width + x] >= thr { busy += 1 }
                }
            }
            let alone = ring > 0 ? max(0, 1 - 4 * Double(busy) / Double(ring)) : 0
            let elongation = max(w, h) / min(w, h)
            let score = Double(area) / (w * h) * alone / elongation.squareRoot() * min(1, Double(area) / 6)
            guard score > 0.1 else { continue }
            out.append((score, [fx, fy, Double(area), Double(peak), elongation, score]))
        }
        return out.sorted { $0.score > $1.score }.prefix(keep).map { $0.b }
    }

    func writeDebug(to folder: URL, t: Double) throws {
        guard frames.count == 3 else { return }
        func pgm(_ px: [UInt8], _ name: String) throws {
            var d = "P5\n\(width) \(height)\n255\n".data(using: .ascii)!
            d.append(contentsOf: px)
            try d.write(to: folder.appendingPathComponent(name))
        }
        try pgm(frames[2], "corridor-frame.pgm")
        let c = frames[2], p1 = frames[1], p2 = frames[0]
        var d = [UInt8](repeating: 0, count: c.count)
        for i in 0..<c.count {
            let a = abs(Int(c[i]) - Int(p1[i])), b = abs(Int(c[i]) - Int(p2[i]))
            d[i] = UInt8(min(255, 4 * min(a, b)))
        }
        try pgm(d, "corridor-diff.pgm")
    }
}

/// The edges in a small copy of the frame, to measure how far the camera has turned since another one: patches all over the
/// picture are looked for nearby, and the shift most of them agree on counts. People move, but they are few patches.
struct Outline {
    let w: Int, h: Int, fine: [Int32]
    let cw: Int, ch: Int, coarse: [Int32]

    init?(_ image: CGImage) {
        w = 640; h = 360; cw = 160; ch = 90
        guard let a = Outline.edges(image, w, h), let b = Outline.edges(image, cw, ch) else { return nil }
        fine = a; coarse = b
    }

    static func edges(_ image: CGImage, _ w: Int, _ h: Int) -> [Int32]? {
        var px = [UInt8](repeating: 0, count: w * h)
        let ok = px.withUnsafeMutableBytes { p -> Bool in
            guard let c = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            c.interpolationQuality = .medium
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        var out = [Int32](repeating: 0, count: w * h)
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let i = y * w + x
                out[i] = Int32(min(80, abs(Int(px[i + 1]) - Int(px[i - 1])) + abs(Int(px[i + w]) - Int(px[i - w]))))
            }
        }
        return out
    }

    /// The best place for a patch near (gx, gy) shifts away, with its cost as a share of the usual cost there.
    private static func find(_ a: [Int32], _ b: [Int32], _ w: Int, _ h: Int, x: Int, y: Int, bw: Int, bh: Int,
                             gx: Int, gy: Int, rx: Int, ry: Int) -> (dx: Int, dy: Int, share: Double)? {
        var best = Int.max, bx = 0, by = 0, total = 0, count = 0
        a.withUnsafeBufferPointer { a in b.withUnsafeBufferPointer { b in
            for dy in (gy - ry)...(gy + ry) where y + dy >= 0 && y + dy + bh <= h {
                for dx in (gx - rx)...(gx + rx) where x + dx >= 0 && x + dx + bw <= w {
                    var c = 0
                    for j in 0..<bh {
                        let p = (y + j) * w + x, q = (y + dy + j) * w + x + dx
                        for i in 0..<bw { c += Int(abs(a[p + i] - b[q + i])) }
                    }
                    total += c; count += 1
                    if c < best { best = c; bx = dx; by = dy }
                }
            }
        } }
        guard count > 0, total > 0 else { return nil }
        return (bx, by, Double(best) / (Double(total) / Double(count)))
    }

    /// (dx, dy) in the frame, y down: where this picture's things are in the other one. nil if the patches don't agree.
    func moved(to o: Outline) -> (Double, Double)? {
        var got: [(Int, Int)] = []
        for y in stride(from: 4, to: ch - 20, by: 14) {
            for x in stride(from: 4, to: cw - 28, by: 25) {
                var energy = 0
                for j in 0..<16 { for i in 0..<24 { energy += Int(coarse[(y + j) * cw + x + i]) } }
                guard energy > 24 * 16 * 6,
                      let a = Outline.find(coarse, o.coarse, cw, ch, x: x, y: y, bw: 24, bh: 16, gx: 0, gy: 0, rx: 24, ry: 10),
                      a.share < 0.7,
                      let b = Outline.find(fine, o.fine, w, h, x: x * 4, y: y * 4, bw: 96, bh: 64, gx: a.dx * 4, gy: a.dy * 4, rx: 4, ry: 4)
                else { continue }
                got.append((b.dx, b.dy))
            }
        }
        guard got.count >= 5 else { return nil }
        let votes = got.map { g in got.filter { abs($0.0 - g.0) <= 3 && abs($0.1 - g.1) <= 3 } }
        let most = votes.max { $0.count < $1.count }!
        guard most.count * 5 >= got.count * 2, most.count >= 4 else { return nil }
        return (Double(most.map { $0.0 }.reduce(0, +)) / Double(most.count * w), Double(most.map { $0.1 }.reduce(0, +)) / Double(most.count * h))
    }
}
