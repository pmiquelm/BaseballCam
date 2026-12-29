import CoreImage
import Foundation
import Vision

/// `directorlab pitchscan`: every frame of a clip, at its full frame rate, read for what a pitch looks like
/// (Tools/Bench/pitches.py turns it into pitches). A lab tool: nothing in the app uses it.
///
/// Three regions come from the bench run's analysis.jsonl (median role boxes):
/// - mound: around the pitcher, with room for the stride. Motion (how much, and where in the box) and the
///   pitcher's body pose (Vision) on every frame.
/// - plate: catcher, batter and umpire. Motion, split into the top and bottom half.
/// - corridor: from the pitcher's hand to the catcher's mitt, at up to full resolution. Small moving blobs,
///   by three-frame differencing: candidates for the ball in flight. Linking them into a flight is left to
///   Python, where it can be tuned in seconds.
///
/// Output: one JSON line per frame in <out>/pitchscan.jsonl, after a header line with the regions.
enum PitchScan {
    /// Top-left-normalised rectangles in the frame.
    struct Regions: Codable {
        var mound: CGRect
        var plate: CGRect
        var corridor: CGRect
        /// The pitcher's median height, as a fraction of the frame height (sizes the ball).
        var pitcherHeight: Double
    }

    struct Options {
        var poseRate = 10.0        // pose requests a second: about 0.17 s each on the Intel Mac, 94% of a scan at 60
        var corridorMaxWidth = 720 // pixels; the corridor is read at full resolution up to this
        var debugFrameAt: Double?  // write the corridor and its difference image at this time, then stop
        var poseOnCPU = false      // Vision's pose network on the CPU instead of the GPU
        var start: Double = 0      // seconds into the clip
        var length: Double?        // seconds to scan; nil = to the end
    }

    // MARK: regions

    static func regions(fromAnalysis url: URL) throws -> Regions {
        var boxes: [String: [CGRect]] = ["P": [], "C": [], "B": [], "U": []]
        var n = 0
        for line in jsonlLines(url) {
            n += 1
            if n % 3 != 0 { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let f = obj["features"] as? [String: Any], let people = f["personBoxes"] as? [[String: Any]] else { continue }
            for p in people {
                guard let role = p["role"] as? String, boxes[role] != nil,
                      let x = p["x"] as? Double, let y = p["y"] as? Double, let w = p["w"] as? Double, let h = p["h"] as? Double
                else { continue }
                boxes[role]!.append(CGRect(x: x, y: y, width: w, height: h))
            }
        }
        func median(_ r: [CGRect]) -> CGRect? {
            guard r.count >= 20 else { return nil }
            func m(_ k: (CGRect) -> CGFloat) -> CGFloat { r.map(k).sorted()[r.count / 2] }
            return CGRect(x: m { $0.minX }, y: m { $0.minY }, width: m { $0.width }, height: m { $0.height })
        }
        guard let p = median(boxes["P"]!) else { throw LabError("No pitcher in \(url.path): run analyze first") }
        let plateBoxes = ["C", "B", "U"].compactMap { median(boxes[$0]!) }
        guard !plateBoxes.isEmpty else { throw LabError("No catcher, batter or umpire in \(url.path)") }
        let plateUnion = plateBoxes.dropFirst().reduce(plateBoxes[0]) { $0.union($1) }

        func clamp(_ r: CGRect) -> CGRect {
            let x = max(0, r.minX), y = max(0, r.minY)
            return CGRect(x: x, y: y, width: min(1, r.maxX) - x, height: min(1, r.maxY) - y)
        }
        // Mound: the stride and the arm swing reach about a body height to either side.
        let mound = clamp(CGRect(x: p.midX - p.height * 0.9, y: p.minY - p.height * 0.35,
                                 width: p.height * 1.8, height: p.height * 1.6))
        let plate = clamp(plateUnion.insetBy(dx: -plateUnion.width * 0.2, dy: -plateUnion.height * 0.15))
        // Corridor: from above the pitcher's head to the catcher's knees, as wide as both groups plus a margin.
        let top = p.minY - p.height * 0.3
        let bottom = plateUnion.minY + plateUnion.height * 0.75
        let left = min(p.minX, plateUnion.minX) - p.height * 0.5
        let right = max(p.maxX, plateUnion.maxX) + p.height * 0.5
        let corridor = clamp(CGRect(x: left, y: top, width: right - left, height: bottom - top))
        return Regions(mound: mound, plate: plate, corridor: corridor, pitcherHeight: Double(p.height))
    }

    // MARK: scan

    static func run(video url: URL, analysis: URL, out: URL, options: Options, progress: (Double) -> Void) async throws {
        let regions = try regions(fromAnalysis: analysis)
        let source = try await FrameSource.open(url, start: options.start, length: options.length, maxWidth: 3840)
        let size = source.size
        let ctx = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let path = out.appendingPathComponent("pitchscan.jsonl")
        FileManager.default.createFile(atPath: path.path, contents: nil)
        guard let file = try? FileHandle(forWritingTo: path) else { throw LabError("Can't write \(path.path)") }
        defer { try? file.close() }

        let moundGrid = Gray(region: regions.mound, frame: size, maxWidth: 96)
        let plateGrid = Gray(region: regions.plate, frame: size, maxWidth: 96)
        let corridor = Gray(region: regions.corridor, frame: size, maxWidth: CGFloat(options.corridorMaxWidth))
        // A ball is about 1/25 of a pitcher's height across (2.9 in against ~6 ft), more with motion blur.
        let pitcherPx = regions.pitcherHeight * Double(size.height) * Double(corridor.scale)
        let ballMaxArea = max(16, Int(pow(pitcherPx * 0.12, 2)))
        // Half of the ball's area at the mound, where it is smallest: smaller specks are noise and edges.
        let ballMinArea = max(2, Int(0.5 * .pi / 4 * pow(pitcherPx / 25, 2)))

        let header: [String: Any] = [
            "pitchscan": 1, "video": url.absoluteString, "fps": source.fps, "size": [size.width, size.height],
            "regions": ["mound": rect(regions.mound), "plate": rect(regions.plate), "corridor": rect(regions.corridor)],
            "pitcherHeight": regions.pitcherHeight, "corridorScale": corridor.scale, "ballMinArea": ballMinArea, "ballMaxArea": ballMaxArea,
            "fields": ["m": "mound motion: [mean, centroid x, centroid y, top-half mean, bottom-half mean], x/y in the frame",
                       "p": "plate motion: [mean, top-half mean, bottom-half mean]",
                       "b": "ball candidates in the corridor: [[x, y, area px, peak difference, elongation, score]], most ball-like first",
                       "j": "pitcher pose: 15 joints (BodyPose.jointNames) as x, y, confidence in the frame; absent = not run or nobody",
                       "g": "global change: most of the frame changed at once (camera shake, exposure)"],
        ]
        file.write(try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]))
        file.write("\n".data(using: .utf8)!)

        let poseEvery = options.poseRate > 0 ? max(1, Int((source.fps / options.poseRate).rounded())) : Int.max
        let pose = VNDetectHumanBodyPoseRequest()
        pose.usesCPUOnly = options.poseOnCPU
        var frame = 0
        let total = max(1, (options.length ?? (source.duration - options.start)) * source.fps)
        var line = ""
        // Seconds spent in each stage, printed at the end: decode, region reads, blobs, pose, writing.
        var spent = [Double](repeating: 0, count: 5)
        var clock = CFAbsoluteTimeGetCurrent()
        func lap(_ i: Int) { let now = CFAbsoluteTimeGetCurrent(); spent[i] += now - clock; clock = now }
        defer {
            let names = ["decode", "regions", "blobs", "pose", "write"]
            let all = max(1e-9, spent.reduce(0, +))
            FileHandle.standardError.write(("\n\(frame) frames in \(String(format: "%.0f", all)) s (\(String(format: "%.1f", Double(frame) / all)) fps): "
                + zip(names, spent).map { "\($0) \(String(format: "%.0f%%", 100 * $1 / all))" }.joined(separator: ", ") + "\n").data(using: .utf8)!)
        }
        // One pool per frame: Core Image and Vision autorelease their frame buffers, which the kernel holds. Without
        // it a scan keeps about 40 MB a second, invisible in the process's own memory, until swap fills the disk.
        while try autoreleasepool(invoking: { () throws -> Bool in
            guard let (t, image) = source.next() else { return false }
            frame += 1
            lap(0)
            moundGrid.read(image, ctx)
            plateGrid.read(image, ctx)
            corridor.read(image, ctx)
            lap(1)
            var o: [String: Any] = ["t": round3(t)]
            if let m = moundGrid.motion() { o["m"] = m.map(round3) }
            if let p = plateGrid.motion() { o["p"] = [p[0], p[3], p[4]].map(round3) }
            let (blobs, global) = corridor.blobs(minArea: ballMinArea, maxArea: ballMaxArea)
            if global { o["g"] = 1 }
            if !blobs.isEmpty { o["b"] = blobs.map { b in b.map(round3) } }
            lap(2)
            if frame % poseEvery == 0, let j = pitcherPose(image, region: regions.mound, frame: size, request: pose) {
                o["j"] = j.map(round3)
            }
            lap(3)
            if let at = options.debugFrameAt, t >= at {
                try corridor.writeDebug(to: out, t: t)
                print("Wrote the corridor at \(String(format: "%.2f", t)) s to \(out.path)")
                return false
            }
            line = String(data: try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), encoding: .utf8)! + "\n"
            file.write(line.data(using: .utf8)!)
            if frame % 30 == 0 { progress(Double(frame) / total) }
            lap(4)
            return true
        }) {}
        progress(1)
    }

    private static func rect(_ r: CGRect) -> [Double] { [r.minX, r.minY, r.width, r.height].map { round3(Double($0)) } }
    private static func round3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }

    /// The pitcher's 15 joints in the frame (top-left, normalised) with confidence, from the body nearest the
    /// mound box's centre; nil if Vision sees nobody.
    private static func pitcherPose(_ image: CIImage, region: CGRect, frame: CGSize, request: VNDetectHumanBodyPoseRequest) -> [Double]? {
        let ci = CGRect(x: region.minX * frame.width, y: (1 - region.maxY) * frame.height,
                        width: region.width * frame.width, height: region.height * frame.height).integral
        let crop = image.cropped(to: ci).transformed(by: CGAffineTransform(translationX: -ci.minX, y: -ci.minY))
        let handler = VNImageRequestHandler(ciImage: crop, orientation: .up, options: [:])
        guard (try? handler.perform([request])) != nil, let results = request.results, !results.isEmpty else { return nil }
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
        let cx = Double(region.midX), cy = Double(region.midY)
        let best = results.map(joints).min { a, b in
            func d(_ j: [Double]) -> Double {
                let seen = stride(from: 0, to: j.count, by: 3).filter { j[$0] >= 0 }
                guard !seen.isEmpty else { return 9 }
                let x = seen.map { j[$0] }.reduce(0, +) / Double(seen.count), y = seen.map { j[$0 + 1] }.reduce(0, +) / Double(seen.count)
                return hypot(x - cx, y - cy)
            }
            return d(a) < d(b)
        }
        return best
    }
}

/// A region of the frame read as 8-bit grey, with the last three frames kept for differencing.
private final class Gray {
    let region: CGRect       // top-left normalised
    let ciRect: CGRect       // in the CIImage (bottom-left origin, pixels)
    let width: Int, height: Int
    let scale: CGFloat
    private var frames: [[UInt8]] = []

    init(region: CGRect, frame: CGSize, maxWidth: CGFloat) {
        self.region = region
        ciRect = CGRect(x: region.minX * frame.width, y: (1 - region.maxY) * frame.height,
                        width: region.width * frame.width, height: region.height * frame.height).integral
        scale = min(1, maxWidth / max(1, ciRect.width))
        width = max(8, Int((ciRect.width * scale).rounded()))
        height = max(8, Int((ciRect.height * scale).rounded()))
    }

    func read(_ image: CIImage, _ ctx: CIContext) {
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
        return (out.sorted { $0.score > $1.score }.prefix(12).map { $0.b }, false)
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
