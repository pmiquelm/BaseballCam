import AVFoundation
import CoreGraphics

/// Writes a synthetic 40 s "game" for smoke tests: a still field with a slowly moving pitcher,
/// a burst of running players from 15 s to 23 s, then calm again. The director should cut to
/// wide during the burst and back to zoom afterwards.
enum TestVideo {
    static func write(to url: URL, width: Int = 1280, height: Int = 720, fps: Int = 30, seconds: Int = 40) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? LabError("cannot write test video") }
        writer.startSession(atSourceTime: .zero)

        // Fixed "field" texture (deterministic).
        var rng = SplitMix(seed: 42)
        let patches: [(CGRect, CGFloat)] = (0..<200).map { _ in
            (CGRect(x: rng.next() * Double(width), y: rng.next() * Double(height),
                    width: 20 + rng.next() * 80, height: 10 + rng.next() * 40), CGFloat(0.25 + rng.next() * 0.3))
        }
        let runners: [(x: Double, y: Double, vx: Double, vy: Double)] = (0..<14).map { _ in
            (rng.next() * Double(width), 0.2 * Double(height) + rng.next() * 0.6 * Double(height),
             (rng.next() - 0.5) * 700, (rng.next() - 0.5) * 200)
        }

        for i in 0..<(fps * seconds) {
            let t = Double(i) / Double(fps)
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            guard let pool = adaptor.pixelBufferPool else { throw LabError("no pixel buffer pool") }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { throw LabError("no pixel buffer") }

            CVPixelBufferLockBaseAddress(buffer, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            ctx.setFillColor(CGColor(red: 0.15, green: 0.45, blue: 0.2, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            for (rect, g) in patches {
                ctx.setFillColor(CGColor(red: 0.1, green: g + 0.2, blue: 0.15, alpha: 1))
                ctx.fill(rect)
            }
            // Pitcher: small, slow movement (the "calm" baseline).
            let px = Double(width) / 2 + sin(t * 2) * 6, py = Double(height) * 0.55
            ctx.setFillColor(CGColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: px - 8, y: py - 20, width: 16, height: 40))
            // Ball in play: players running.
            if t >= 15 && t < 23 {
                let dt = t - 15
                for r in runners {
                    let x = (r.x + r.vx * dt).truncatingRemainder(dividingBy: Double(width))
                    let y = r.y + r.vy * dt
                    ctx.fillEllipse(in: CGRect(x: (x + Double(width)).truncatingRemainder(dividingBy: Double(width)) - 10,
                                               y: y - 25, width: 20, height: 50))
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error { throw error }
    }
}

/// Small deterministic RNG (0..<1).
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> Double {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        z ^= z >> 31
        return Double(z >> 11) / Double(1 << 53)
    }
}
