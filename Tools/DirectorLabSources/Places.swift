import AVFoundation
import CoreImage
import Foundation
import Vision

/// Finding the pitcher without the director's roles (Tools/Bench/mound.py decides; nothing in the app uses this).
///
/// `people` looks for everybody once a second, in enlarged overlapping tiles, so small players behind a net are seen too:
/// {"t", "p": [[x, y, w, h, confidence]]}, top-left, normalised.
///
/// `places` reads the body pose and the motion at a few places in one go, where the pitcher may be standing. Each place gets
/// a file like a pitch scan's with only its header, `m` and `j`, so that the delivery signal can be tried on it.
enum Places {
    static func people(video url: URL, every: Double, soften: Double = 0, out: URL, progress: (Double) -> Void) async throws {
        let asset = AVURLAsset(url: url)
        let end = try await asset.load(.duration).seconds
        // First the camera's own movement, as in a wide scan; boxes stay where they are in the picture.
        let moves = await PitchScan.cameraShifts(url, start: 0, length: nil, pitcherHeight: 0.06)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)
        let ctx = CIContext(options: [.cacheIntermediates: false])
        let request = VNDetectHumanRectanglesRequest()
        request.upperBodyOnly = false
        // Three sizes of tile: near, middle and far players.
        var tiles: [CGRect] = []
        for w in [0.5, 0.25, 0.16] {
            for x in stride(from: 0.0, through: 1 - w / 2, by: w / 2) {
                for y in stride(from: w == 0.5 ? 0.25 : 0.2, through: 1 - w / 2, by: w / 2) {
                    tiles.append(CGRect(x: min(x, 1 - w), y: min(y, 1 - w), width: w, height: w))
                }
            }
        }
        var lines = [String(data: try JSONSerialization.data(withJSONObject: ["moves": moves.map { [$0.t, $0.dx, $0.dy].map(round4) }]), encoding: .utf8)!]
        for t in stride(from: 0.0, to: end, by: every) {
            try autoreleasepool {
                guard let sharp = try? gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil) else { return }
                // Blurred a little, a net in front of the camera goes away and the players stay.
                var img = sharp
                if soften > 0 {
                    let ci = CIImage(cgImage: sharp)
                    let soft = ci.clampedToExtent().applyingGaussianBlur(sigma: soften * Double(sharp.width) / 1920).cropped(to: ci.extent)
                    img = ctx.createCGImage(soft, from: ci.extent) ?? sharp
                }
                let W = Double(img.width), H = Double(img.height)
                var found: [(CGRect, Double)] = []
                for r in tiles {
                    let px = CGRect(x: r.minX * W, y: r.minY * H, width: r.width * W, height: r.height * H).integral
                    guard let tile = img.cropping(to: px) else { continue }
                    guard (try? VNImageRequestHandler(cgImage: tile, options: [:]).perform([request])) != nil else { continue }
                    for o in request.results ?? [] {
                        let b = o.boundingBox
                        // somebody cut by the tile's edge is whole in the next one
                        let cut = (b.minX < 0.01 && r.minX > 0) || (b.maxX > 0.99 && r.maxX < 0.999)
                            || (b.minY < 0.01 && r.maxY < 0.999) || (b.maxY > 0.99 && r.minY > 0)
                        if cut || o.confidence < 0.3 { continue }
                        found.append((CGRect(x: r.minX + b.minX * r.width, y: r.minY + (1 - b.maxY) * r.height,
                                             width: b.width * r.width, height: b.height * r.height), Double(o.confidence)))
                    }
                }
                var kept: [(CGRect, Double)] = []
                for f in found.sorted(by: { $0.1 > $1.1 }) where !kept.contains(where: { k in
                    let i = k.0.intersection(f.0)
                    return !i.isNull && i.width * i.height > 0.45 * min(k.0.width * k.0.height, f.0.width * f.0.height)
                }) { kept.append(f) }
                let o: [String: Any] = ["t": round3(t), "p": kept.map { [$0.0.minX, $0.0.minY, $0.0.width, $0.0.height, $0.1].map { round4(Double($0)) } }]
                lines.append(String(data: try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), encoding: .utf8)!)
            }
            progress(t / end)
        }
        try (lines.joined(separator: "\n") + "\n").write(to: out, atomically: true, encoding: .utf8)
    }

    /// places: [x, y of the feet, height], normalised, top-left.
    static func scan(video url: URL, places: [[Double]], moves given: [(t: Double, dx: Double, dy: Double)]? = nil, rate: Double = 10, out: URL, progress: (Double) -> Void) async throws {
        let source = try await FrameSource.open(url, maxWidth: 3840)
        let size = source.size
        let ctx = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let grids = places.map { Gray(region: PitchScan.moundBox(x: $0[0], feet: $0[1], height: $0[2]), frame: size, maxWidth: 96) }
        var text = places.indices.map { i -> String in
            let r = grids[i].region
            let h: [String: Any] = ["pitchscan": 1, "place": places[i], "fps": source.fps, "size": [size.width, size.height], "pitcherHeight": places[i][2],
                                    "regions": ["mound": [r.minX, r.minY, r.width, r.height].map { round3(Double($0)) }]]
            return String(data: try! JSONSerialization.data(withJSONObject: h, options: [.sortedKeys]), encoding: .utf8)! + "\n"
        }
        let pose = VNDetectHumanBodyPoseRequest()
        let every = max(1, Int((source.fps / rate).rounded()))
        var moves: [(t: Double, dx: Double, dy: Double)]
        if let given = given { moves = given } else { moves = await PitchScan.cameraShifts(url, start: 0, length: nil, pitcherHeight: places.map { $0[2] }.min() ?? 0.06) }
        var shift = (dx: 0.0, dy: 0.0)
        var frame = 0
        let total = max(1, source.duration * source.fps)
        while try autoreleasepool(invoking: { () throws -> Bool in
            guard let (t, image) = source.next() else { return false }
            frame += 1
            while let m = moves.first, t >= m.t {
                moves.removeFirst()
                shift = (m.dx, m.dy)
                for g in grids { g.shift(m.dx, m.dy, frame: size) }
            }
            for (i, g) in grids.enumerated() {
                g.read(image, ctx)
                var o: [String: Any] = ["t": round3(t)]
                if shift.dx != 0 || shift.dy != 0 { o["o"] = [round3(shift.dx), round3(shift.dy)] }
                if let m = g.motion() { o["m"] = m.map(round3) }
                if frame % every == 0, let j = PitchScan.pitcherPose(image, region: g.region, frame: size, request: pose) { o["j"] = j.map(round3) }
                text[i] += String(data: try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), encoding: .utf8)! + "\n"
            }
            if frame % 60 == 0 { progress(Double(frame) / total) }
            return true
        }) {}
        for i in places.indices { try text[i].write(to: out.appendingPathComponent("place\(i).jsonl"), atomically: true, encoding: .utf8) }
    }

    private static func round3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }
    private static func round4(_ v: Double) -> Double { (v * 10000).rounded() / 10000 }
}
