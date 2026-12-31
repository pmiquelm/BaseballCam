import CoreImage
import AVFoundation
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
        var moves: [(t: Double, dx: Double, dy: Double)]?  // the camera's movement as live.py worked it out, instead of cameraShifts
        var wide = false           // the second scan: follow the camera when it moves (o), bodies at the
                                   // plate (q), and ball candidates against each pixel's own noise (c)
        var givenRegions = false   // the regions come from Tools/Bench/mound.py instead of an analysis
        var plateRate = 10.0       // wide: plate pose requests a second
    }

    // MARK: regions

    /// {"mound", "plate", "corridor": [x, y, width, height], "pitcherHeight"}, normalised, top-left.
    static func regions(fromFile url: URL) throws -> Regions {
        guard let o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any], let h = o["pitcherHeight"] as? Double
        else { throw LabError("No regions in \(url.path)") }
        func box(_ k: String) throws -> CGRect {
            guard let v = o[k] as? [Double], v.count == 4 else { throw LabError("No \(k) in \(url.path)") }
            return CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
        }
        return Regions(mound: try box("mound"), plate: try box("plate"), corridor: try box("corridor"), pitcherHeight: h)
    }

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
        let mound = moundBox(x: p.midX, feet: p.maxY, height: p.height)
        let plate = clamp(plateUnion.insetBy(dx: -plateUnion.width * 0.2, dy: -plateUnion.height * 0.15))
        // Corridor: from above the pitcher's head to the catcher's knees, as wide as both groups plus a margin.
        let top = p.minY - p.height * 0.3
        let bottom = plateUnion.minY + plateUnion.height * 0.75
        let left = min(p.minX, plateUnion.minX) - p.height * 0.5
        let right = max(p.maxX, plateUnion.maxX) + p.height * 0.5
        let corridor = clamp(CGRect(x: left, y: top, width: right - left, height: bottom - top))
        return Regions(mound: mound, plate: plate, corridor: corridor, pitcherHeight: Double(p.height))
    }

    /// Around a pitcher standing at x: the stride and the arm swing reach about a body height to either side.
    static func moundBox(x: Double, feet: Double, height h: Double) -> CGRect {
        CGRect(x: x - h * 0.9, y: feet - h * 1.35, width: h * 1.8, height: h * 1.6).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    /// How far the camera has moved over time, as a shift of the regions: [(from second, dx, dy)]. Measured from the picture
    /// itself (every 2 s against the first one), not from the pitcher, whose label jumps to an umpire when he is hidden.
    /// The regions come from where people stand most of the clip, so a shift is counted from the camera's usual place.
    /// Only for saved files; a stream isn't followed.
    static func cameraShifts(_ url: URL, start: Double, length: Double?, pitcherHeight h: Double) async -> [(t: Double, dx: Double, dy: Double)] {
        let seen = await cameraPlaces(url, start: start, length: length)
        guard seen.count > 10 else { return [] }
        func med(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
        let x0 = med(seen.map(\.x)), y0 = med(seen.map(\.y))
        var out: [(t: Double, dx: Double, dy: Double)] = [], now = (0.0, 0.0)
        for i in seen.indices {   // the median of three, so one bad match doesn't count
            let near = seen[max(0, i - 1)...min(seen.count - 1, i + 1)]
            let dx = med(near.map(\.x)) - x0, dy = med(near.map(\.y)) - y0
            guard abs(dx) < 0.3, abs(dy) < 0.3, hypot(dx * 16 / 9, dy) < 6 * h else { continue }
            guard hypot((dx - now.0) * 16 / 9, dy - now.1) > h / 6 else { continue }
            now = (dx, dy)
            out.append((seen[i].t, dx, dy))
        }
        return out
    }

    /// Where the picture is every 2 s against the clip's first one. Each entry needs only the picture at its own time.
    static func cameraPlaces(_ url: URL, start: Double, length: Double?) async -> [(t: Double, x: Double, y: Double)] {
        guard url.isFileURL, url.fragment == nil else { return [] }
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration) else { return [] }
        let end = min(duration.seconds, start + (length ?? .infinity))
        let gen = AVAssetImageGenerator(asset: asset)
        gen.maximumSize = CGSize(width: 640, height: 640)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        var first: Outline?, seen: [(t: Double, x: Double, y: Double)] = []
        for t in stride(from: start, to: end, by: 2) {
            autoreleasepool {
                guard let img = try? gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil),
                      let now = Outline(img) else { return }
                guard let ref = first else { first = now; seen.append((t, 0, 0)); return }
                if let m = ref.moved(to: now) { seen.append((t, m.0, m.1)) }
            }
        }
        return seen
    }

    /// live.py's [[from second, dx, dy]].
    static func moves(fromFile path: String) throws -> [(t: Double, dx: Double, dy: Double)] {
        let v = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [[Double]] ?? []
        return v.map { ($0[0], $0[1], $0[2]) }
    }

    // MARK: scan

    static func run(video url: URL, analysis: URL, out: URL, options: Options, progress: (Double) -> Void) async throws {
        let regions = try options.givenRegions ? regions(fromFile: analysis) : regions(fromAnalysis: analysis)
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

        var moves = options.moves != nil ? options.moves! : options.wide
            ? await cameraShifts(url, start: options.start, length: options.length, pitcherHeight: regions.pitcherHeight) : []
        var shift = (dx: 0.0, dy: 0.0)
        for m in moves { FileHandle.standardError.write("camera moved at \(m.t) s: \(round3(m.dx)), \(round3(m.dy))\n".data(using: .utf8)!) }
        let plateEvery = max(1, Int((source.fps / max(0.1, options.plateRate)).rounded()))

        let header: [String: Any] = [
            "pitchscan": options.wide ? 2 : 1, "video": url.absoluteString, "fps": source.fps, "size": [size.width, size.height],
            "regions": ["mound": rect(regions.mound), "plate": rect(regions.plate), "corridor": rect(regions.corridor)],
            "pitcherHeight": regions.pitcherHeight, "corridorScale": corridor.scale, "ballMinArea": ballMinArea, "ballMaxArea": ballMaxArea,
            "fields": ["m": "mound motion: [mean, centroid x, centroid y, top-half mean, bottom-half mean], x/y in the frame",
                       "p": "plate motion: [mean, top-half mean, bottom-half mean]",
                       "b": "ball candidates in the corridor: [[x, y, area px, peak difference, elongation, score]], most ball-like first",
                       "j": "pitcher pose: 15 joints (BodyPose.jointNames) as x, y, confidence in the frame; absent = not run or nobody",
                       "o": "wide scan: the regions are shifted by [dx, dy] in this frame, following the camera",
                       "q": "wide scan: bodies in the plate region, each like j",
                       "c": "wide scan: ball candidates like b, found against a 0.25 s background and each pixel's own noise; peak in tenths of the noise",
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
            while let m = moves.first, t >= m.t {
                moves.removeFirst()
                shift = (m.dx, m.dy)
                for g in [moundGrid, plateGrid, corridor] { g.shift(m.dx, m.dy, frame: size) }
            }
            moundGrid.read(image, ctx)
            plateGrid.read(image, ctx)
            corridor.read(image, ctx)
            lap(1)
            var o: [String: Any] = ["t": round3(t)]
            if let m = moundGrid.motion() { o["m"] = m.map(round3) }
            if let p = plateGrid.motion() { o["p"] = [p[0], p[3], p[4]].map(round3) }
            let (blobs, global) = corridor.blobs(minArea: ballMinArea, maxArea: ballMaxArea)
            if global { o["g"] = 1 }
            if options.wide {
                if shift.dx != 0 || shift.dy != 0 { o["o"] = [round3(shift.dx), round3(shift.dy)] }
                let quiet = corridor.quietBlobs(fps: source.fps, minArea: ballMinArea, maxArea: ballMaxArea)
                if !quiet.isEmpty { o["c"] = quiet.map { b in b.map(round3) } }
            }
            if !blobs.isEmpty { o["b"] = blobs.map { b in b.map(round3) } }
            lap(2)
            if frame % poseEvery == 0, let j = pitcherPose(image, region: moundGrid.region, frame: size, request: pose) {
                o["j"] = j.map(round3)
            }
            if options.wide, frame % plateEvery == 0 {
                let q = bodies(image, region: plateGrid.region, frame: size, request: pose).filter { b in
                    stride(from: 2, to: b.count, by: 3).filter { b[$0] > 0.2 }.count >= 6
                }
                if !q.isEmpty { o["q"] = q.map { $0.map(round3) } }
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
    static func pitcherPose(_ image: CIImage, region: CGRect, frame: CGSize, request: VNDetectHumanBodyPoseRequest) -> [Double]? {
        let cx = Double(region.midX), cy = Double(region.midY)
        return bodies(image, region: region, frame: frame, request: request).min { a, b in
            func d(_ j: [Double]) -> Double {
                let seen = stride(from: 0, to: j.count, by: 3).filter { j[$0] >= 0 }
                guard !seen.isEmpty else { return 9 }
                let x = seen.map { j[$0] }.reduce(0, +) / Double(seen.count), y = seen.map { j[$0 + 1] }.reduce(0, +) / Double(seen.count)
                return hypot(x - cx, y - cy)
            }
            return d(a) < d(b)
        }
    }

    /// Every body Vision sees in a region: 15 joints in the frame (top-left, normalised) with confidence.
    private static func bodies(_ image: CIImage, region: CGRect, frame: CGSize, request: VNDetectHumanBodyPoseRequest) -> [[Double]] {
        let ci = CGRect(x: region.minX * frame.width, y: (1 - region.maxY) * frame.height,
                        width: region.width * frame.width, height: region.height * frame.height).integral
        let crop = image.cropped(to: ci).transformed(by: CGAffineTransform(translationX: -ci.minX, y: -ci.minY))
        let handler = VNImageRequestHandler(ciImage: crop, orientation: .up, options: [:])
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
}

/// The edges in a small copy of the frame, to measure how far the camera has turned since another one: patches all over the
/// picture are looked for nearby, and the shift most of them agree on counts. People move, but they are few patches.
private struct Outline {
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
