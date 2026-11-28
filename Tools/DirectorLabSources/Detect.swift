import AVFoundation
import CoreImage
import CoreText
import Foundation

/// `directorlab detect`: runs the analyzer on sampled moments of a video and writes stills you can look at:
/// the full frame with the debug drawing, a zoomed crop of the plate area, contact sheets, and detect.json.
/// The fast loop for working on people detection and roles.
///
/// Each sample is analysed like the app would see it: the analyzer gets the `warmup` seconds of frames
/// before it (at the app's analysis rate), so the tracker and role memory are warm. One analyzer is kept
/// across all samples (in time order), so the learned plate and mound build up as they would over a game.
enum Detect {
    struct Options {
        var times: [Double]
        var warmup: Double = 2
        /// Plate crop, normalised, top-left origin. nil = around the learned plate.
        var crop: CGRect?
        var saveFrames = false
        /// Simulated zoom camera, cut from the video at full resolution (see LabCameras).
        var fakeTele: FakeTele?
        /// The analyser's starting estimate of where the zoom picture sits (default: the fake rect).
        var teleNominal: CGRect?
    }

    struct Sample: Codable {
        var t: Double
        var people: Int
        /// People whose box centre is inside the plate crop.
        var plateGroup: Int
        var roles: [String: Int]
        var plate: CGPoint?
        var mound: CGPoint?
        var crop: CGRect
        var boxes: [PersonBox]
        /// Mean analyzer time per frame over the warm-up (ms).
        var msPerFrame: Double
        /// Where the analyser thinks the zoom picture is (x, y, w, h, top-left origin) and from how many matches.
        var tele: [Double]? = nil
        var teleSamples: Int? = nil
    }

    static func run(video: VideoSequence, config: DirectorConfig, options: Options, out: URL) async throws {
        let fm = FileManager.default
        for sub in ["full", "plate", "sheets"] + (options.saveFrames ? ["frames"] : []) {
            try fm.createDirectory(at: out.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        let analyzer = FrameAnalyzer(config: config)
        analyzer.recordBoxes = true
        analyzer.teleNominal = options.teleNominal ?? options.fakeTele?.rect
        let renderer = AnalysisRenderer()
        let ci = CIContext(options: [.cacheIntermediates: false])
        let interval = 1.0 / config.analysisFPS

        var samples: [Sample] = []
        var plateThumbs: [(t: Double, image: CGImage)] = []
        var fullThumbs: [(t: Double, image: CGImage)] = []
        var analyzerTime = 0.0, analyzerFrames = 0
        var lastEnd = -Double.infinity

        let times = options.times.sorted()
        for (n, t) in times.enumerated() {
            // Overlapping warm-ups (dense sampling): continue from where the last one ended.
            let from = max(0, max(t - options.warmup, lastEnd + interval / 2))
            let source = try await SegmentedSource.open(video, start: from, length: t - from + interval / 2,
                                                        maxWidth: options.fakeTele != nil ? LabCameras.sourceWidth : LabCameras.wideWidth)
            var lastAnalysis = -Double.infinity
            var last: (t: Double, image: CIImage, features: FrameFeatures)?
            var sampleTime = 0.0, sampleFrames = 0
            while let frame = source.next() {
                guard frame.t - lastAnalysis >= interval - 0.001, frame.t <= t + 0.001 else { continue }
                lastAnalysis = frame.t
                autoreleasepool {
                    let cameras = LabCameras.split(frame.image, fake: options.fakeTele)
                    let start = CFAbsoluteTimeGetCurrent()
                    if let tele = cameras.tele, let tpb = renderer.pixelBuffer(from: tele) {
                        analyzer.updateTeleMotion(tpb, time: frame.t)
                    }
                    guard let pb = renderer.pixelBuffer(from: cameras.wide) else { return }
                    let f = analyzer.analyzeWideFrame(pb, time: frame.t)
                    let dt = CFAbsoluteTimeGetCurrent() - start
                    sampleTime += dt; sampleFrames += 1
                    last = (frame.t, cameras.wide, f)
                }
            }
            lastEnd = t
            analyzerTime += sampleTime; analyzerFrames += sampleFrames
            guard let last else { print("  \(timecode(t)): no frame"); continue }

            let size = last.image.extent.size
            let line = AnalysisLine(t: last.t, features: last.features, state: "", program: .wide, why: nil)
            let timeline = OverlayTimeline(shots: [], cuts: [], vetoes: [], analysis: [line], liveTiming: false,
                                           crop: nil, videoRect: CGRect(origin: .zero, size: size))
            guard let painter = OverlayPainter(size: size, config: config, timeline: timeline),
                  let scene = painter.sceneImage(for: OverlayFrame(t: last.t, camera: .wide, onAirSince: 0, event: nil,
                                                                   headline: "", detail: "", line: line))
            else { continue }
            let composite = scene.composited(over: last.image)
            guard let cg = ci.createCGImage(composite, from: CGRect(origin: .zero, size: size)) else { continue }

            let boxes = last.features.personBoxes ?? []
            let crop = options.crop ?? plateCrop(scene: last.features.scene, boxes: boxes, aspect: size.width / size.height)
            let name = String(format: "t%07.1f", last.t)
            try png(cg, to: out.appendingPathComponent("full/\(name).png"))
            let cropPx = CGRect(x: crop.minX * size.width, y: crop.minY * size.height,
                                width: crop.width * size.width, height: crop.height * size.height).integral
            if let plate = cg.cropping(to: cropPx) {
                let big = scaled(plate, height: 720, caption: timecode(last.t))
                try png(big, to: out.appendingPathComponent("plate/\(name).png"))
                plateThumbs.append((last.t, plate))
            }
            fullThumbs.append((last.t, cg))
            if options.saveFrames, let raw = ci.createCGImage(last.image, from: last.image.extent) {
                try jpeg(raw, to: out.appendingPathComponent("frames/\(name).jpg"))
            }

            var roles: [String: Int] = [:]
            for b in boxes { if let r = b.role { roles[r, default: 0] += 1 } }
            let inPlate = boxes.filter { crop.contains(CGPoint(x: $0.x + $0.w / 2, y: $0.y + $0.h / 2)) }.count
            samples.append(Sample(t: last.t, people: boxes.count, plateGroup: inPlate, roles: roles,
                                  plate: last.features.scene?.plate, mound: last.features.scene?.mound, crop: crop, boxes: boxes,
                                  msPerFrame: sampleFrames > 0 ? (sampleTime / Double(sampleFrames) * 1000).rounded() : 0,
                                  tele: last.features.teleRegion, teleSamples: last.features.teleSamples))
            FileHandle.standardError.write("\rDetecting \(n + 1)/\(times.count)   ".data(using: .utf8)!)
        }
        FileHandle.standardError.write("\n".data(using: .utf8)!)

        try sheets(plateThumbs, prefix: "plate", cell: CGSize(width: 480, height: 480), out: out)
        try sheets(fullThumbs, prefix: "full", cell: CGSize(width: 640, height: 360), out: out)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(samples).write(to: out.appendingPathComponent("detect.json"))
        let summary = summarize(samples, msPerFrame: analyzerFrames > 0 ? analyzerTime / Double(analyzerFrames) * 1000 : 0)
        try summary.write(to: out.appendingPathComponent("summary.txt"), atomically: true, encoding: .utf8)
        print(summary)
        print("Wrote \(out.path)")
    }

    /// Around the learned plate: the batter, catcher and umpire. Before the plate is learned, around
    /// the biggest people (the plate group is nearest the camera), else the lower middle of the frame.
    static func plateCrop(scene: SceneFeatures?, boxes: [PersonBox], aspect: CGFloat) -> CGRect {
        let h: CGFloat = 0.5, w = h / aspect * 1.0
        var centre = CGPoint(x: 0.5, y: 0.5)
        if let plate = scene?.plate {
            centre = CGPoint(x: plate.x, y: plate.y - 0.2)
        } else if let big = boxes.max(by: { $0.h < $1.h }), big.h > 0.12 {
            centre = CGPoint(x: big.x + big.w / 2, y: big.y + big.h / 2)
        }
        let x = min(max(centre.x - w / 2, 0), 1 - w), y = min(max(centre.y - h / 2, 0), 1 - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    static func summarize(_ samples: [Sample], msPerFrame: Double) -> String {
        guard !samples.isEmpty else { return "No samples." }
        let n = Double(samples.count)
        func pct(_ k: Int) -> String { String(format: "%3.0f%%", Double(k) / n * 100) }
        var s = "Samples          \(samples.count)\n"
        s += String(format: "People per frame %.1f (median %d)\n", Double(samples.map(\.people).reduce(0, +)) / n,
                    samples.map(\.people).sorted()[samples.count / 2])
        s += "Plate group      "
        for k in 0...3 {
            let c = samples.filter { k == 3 ? $0.plateGroup >= 3 : $0.plateGroup == k }.count
            s += "\(k == 3 ? "3+" : "\(k)"): \(c) (\(pct(c)))   "
        }
        s += "\nRoles present    "
        for r in ["P", "C", "U", "B", "R"] {
            let c = samples.filter { ($0.roles[r] ?? 0) > 0 }.count
            s += "\(r): \(c) (\(pct(c)))   "
        }
        let cub = samples.filter { s in ["C", "U", "B"].allSatisfy { r in (s.roles[r] ?? 0) > 0 } }.count
        let all = samples.filter { s in ["P", "C", "U", "B"].allSatisfy { r in (s.roles[r] ?? 0) > 0 } }.count
        s += "\nC+U+B all found  \(cub) (\(pct(cub)))   with P too: \(all) (\(pct(all)))\n"
        s += String(format: "Analyzer         %.0f ms per frame on this Mac\n", msPerFrame)
        s += "\n  time      people plate  roles\n"
        for x in samples {
            let roles = x.roles.sorted { $0.key < $1.key }.map { "\($0.key)\($0.value > 1 ? "×\($0.value)" : "")" }.joined(separator: " ")
            s += "  \(timecode(x.t).padding(toLength: 9, withPad: " ", startingAt: 0)) \(String(format: "%5d %5d", x.people, x.plateGroup))  \(roles)\n"
        }
        return s
    }

    // MARK: - Images

    static func png(_ image: CGImage, to url: URL) throws {
        try write(image, to: url, type: "public.png", properties: [:])
    }

    static func jpeg(_ image: CGImage, to url: URL) throws {
        try write(image, to: url, type: "public.jpeg", properties: [kCGImageDestinationLossyCompressionQuality: 0.9])
    }

    private static func write(_ image: CGImage, to url: URL, type: String, properties: [CFString: Any]) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil) else {
            throw LabError("Cannot write \(url.path)")
        }
        CGImageDestinationAddImage(dest, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw LabError("Cannot write \(url.path)") }
    }

    private static func context(_ size: CGSize) -> CGContext? {
        CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    private static func caption(_ s: String, in ctx: CGContext, at p: CGPoint, size: CGFloat) {
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.7))
        ctx.fill(CGRect(x: p.x - 4, y: p.y - size * 0.3, width: CGFloat(width) + 8, height: size * 1.3))
        ctx.textPosition = p
        CTLineDraw(line, ctx)
    }

    /// Scales an image to `height` pixels tall, with a caption in the corner.
    static func scaled(_ image: CGImage, height: CGFloat, caption text: String) -> CGImage {
        let s = height / CGFloat(image.height)
        let size = CGSize(width: (CGFloat(image.width) * s).rounded(), height: height)
        guard let ctx = context(size) else { return image }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(origin: .zero, size: size))
        caption(text, in: ctx, at: CGPoint(x: 10, y: size.height - 30), size: 20)
        return ctx.makeImage() ?? image
    }

    /// Contact sheets: 12 images per sheet, 4 × 3, each with its time.
    static func sheets(_ images: [(t: Double, image: CGImage)], prefix: String, cell: CGSize, out: URL) throws {
        let columns = 4, rows = 3, per = columns * rows
        for start in stride(from: 0, to: images.count, by: per) {
            let chunk = Array(images[start..<min(start + per, images.count)])
            let size = CGSize(width: cell.width * CGFloat(columns), height: cell.height * CGFloat(rows))
            guard let ctx = context(size) else { continue }
            ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1))
            ctx.fill(CGRect(origin: .zero, size: size))
            ctx.interpolationQuality = .high
            for (i, item) in chunk.enumerated() {
                let col = i % columns, row = i / columns
                let frame = CGRect(x: CGFloat(col) * cell.width, y: size.height - CGFloat(row + 1) * cell.height,
                                   width: cell.width, height: cell.height)
                let s = min(cell.width / CGFloat(item.image.width), cell.height / CGFloat(item.image.height))
                let w = CGFloat(item.image.width) * s, h = CGFloat(item.image.height) * s
                ctx.draw(item.image, in: CGRect(x: frame.midX - w / 2, y: frame.midY - h / 2, width: w, height: h).insetBy(dx: 2, dy: 2))
                caption(timecode(item.t), in: ctx, at: CGPoint(x: frame.minX + 8, y: frame.maxY - 24), size: 16)
            }
            if let img = ctx.makeImage() {
                try png(img, to: out.appendingPathComponent(String(format: "sheets/%@-%02d.png", prefix, start / per + 1)))
            }
        }
    }

    // MARK: - Times

    /// "612.4,640,10:41.5" → seconds.
    static func parseTimes(_ s: String) throws -> [Double] {
        try s.split(separator: ",").map { part in
            let p = part.trimmingCharacters(in: .whitespaces)
            var total = 0.0
            for piece in p.split(separator: ":") {
                guard let v = Double(piece) else { throw LabError("--times: can't read \(p)") }
                total = total * 60 + v
            }
            return total
        }
    }

    /// Times from a file: one per line (or comma-separated); # starts a comment.
    static func readTimes(_ url: URL) throws -> [Double] {
        let text = try String(contentsOf: url, encoding: .utf8)
        return try text.split(whereSeparator: \.isNewline).flatMap { line -> [Double] in
            let content = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            let trimmed = content.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? [] : try parseTimes(trimmed)
        }
    }
}
