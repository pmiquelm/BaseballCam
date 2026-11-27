import AVFoundation
import CoreImage

/// Renders the switched "program" video from the wide file + (real or simulated) tele,
/// using a switch list, with an optional debug overlay. Audio is copied from the wide file.
final class ProgramRenderer {
    struct Options {
        /// nil = same size as the wide video.
        var outputSize: CGSize? = CGSize(width: 1920, height: 1080)
        /// nil = pick from resolution and fps.
        var bitrate: Int?
        var codec: AVVideoCodecType = .h264
        var overlay = true
        /// Use `detectedAt` instead of the back-dated `t`: what a zero-delay live stream would show.
        var liveTiming = false
        /// How long a pitch speed stays on screen.
        var badgeSeconds: Double = 6
    }

    private let context = CIContext(options: [.cacheIntermediates: false])

    func render(wideURL: URL, tele: TeleInput, document: SwitchDocument, analysis: [AnalysisLine],
                vetoes: [SwitchEvent], radar: [RadarReading] = [], start: Double, length: Double?, to outputURL: URL,
                options: Options, progress: (Double) -> Void) async throws {
        let wide = try await FrameSource.open(wideURL, start: start, length: length, maxWidth: 3840)
        var teleSource: SyncedSource?
        if case .file(let url) = tele {
            teleSource = SyncedSource(try await FrameSource.open(url, start: start, length: length, maxWidth: 3840))
        }

        var options = options
        let outputSize = options.outputSize ?? wide.size
        options.outputSize = outputSize
        // Default bitrate ≈ 0.15 bits/pixel for HEVC, 0.25 for H.264 (4K30 HEVC ≈ 37 Mbps).
        let bitsPerPixel = options.codec == .hevc ? 0.15 : 0.25
        let bitrate = options.bitrate ?? Int(Double(outputSize.width) * Double(outputSize.height) * wide.fps * bitsPerPixel)

        try? FileManager.default.removeItem(at: outputURL)
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: options.codec,
            AVVideoWidthKey: Int(outputSize.width),
            AVVideoHeightKey: Int(outputSize.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: wide.fps,
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
            ] as [String: Any],
        ])
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(outputSize.width),
            kCVPixelBufferHeightKey as String: Int(outputSize.height),
        ])
        writer.add(videoInput)

        // Audio passthrough from the wide file.
        let audio = try await AudioPassthrough.make(url: wideURL, start: start, length: length)
        if let audio { writer.add(audio.input) }

        guard writer.startWriting() else { throw LabError("Cannot write \(outputURL.path): \(String(describing: writer.error))") }
        writer.startSession(atSourceTime: CMTime(seconds: start, preferredTimescale: 600))

        let cuts = cutList(document, live: options.liveTiming)
        let vetoTimes = vetoes.map { options.liveTiming ? $0.detectedAt : $0.t }
        var analysisIndex = 0
        var frameCount = 0
        let radarReadings = radar.sorted { $0.t < $1.t }
        var badgeCache: [String: CIImage] = [:]

        while let frame = wide.next() {
            try autoreleasepool {
                let camera = cameraAt(frame.t, cuts: cuts, initial: document.initialCamera)

                var image: CIImage
                switch camera {
                case .wide:
                    image = fit(frame.image, to: outputSize)
                case .tele:
                    switch tele {
                    case .file:
                        image = fit(teleSource?.image(at: frame.t) ?? frame.image, to: outputSize)
                    case .fake(let fake):
                        image = fake.image(from: frame.image, outputSize: outputSize)
                    }
                }

                // Pitch speed badge, from the radar reading until the next pitch / badgeSeconds later.
                if let reading = radarReadings.last(where: { $0.t <= frame.t }), frame.t - reading.t < options.badgeSeconds {
                    let label = SpeedBadge.label(speed: reading.speed, unit: reading.unit)
                    if badgeCache[label] == nil { badgeCache[label] = SpeedBadge.image(text: label, frameHeight: Int(outputSize.height)) }
                    if let badge = badgeCache[label] {
                        let margin = outputSize.height * 0.04
                        let yOffset = options.overlay ? outputSize.height * 0.06 : 0 // stay clear of the debug overlay
                        image = badge.transformed(by: CGAffineTransform(translationX: margin, y: margin + yOffset))
                            .composited(over: image)
                    }
                }

                if options.overlay {
                    while analysisIndex + 1 < analysis.count, analysis[analysisIndex + 1].t <= frame.t { analysisIndex += 1 }
                    let line = analysis.isEmpty ? nil : analysis[analysisIndex]
                    let justCut = cuts.contains { abs($0.t - frame.t) < 0.4 }
                    let vetoNear = vetoTimes.contains { frame.t >= $0 && frame.t - $0 < 1.5 }
                    image = overlay(on: image, camera: camera, line: line, t: frame.t, justCut: justCut, vetoNear: vetoNear,
                                    size: outputSize)
                }

                while !videoInput.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
                guard let pool = adaptor.pixelBufferPool else { throw LabError("No pixel buffer pool") }
                var pb: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
                guard let pb else { throw LabError("Cannot allocate frame") }
                context.render(image, to: pb)
                adaptor.append(pb, withPresentationTime: CMTime(seconds: frame.t, preferredTimescale: 600))

                // Interleave audio up to this frame, otherwise the writer stalls.
                audio?.append(upTo: frame.t)
            }
            frameCount += 1
            if frameCount % 300 == 0 { progress((frame.t - start) / max(length ?? (wide.duration - start), 1)) }
        }

        audio?.append(upTo: .infinity)
        videoInput.markAsFinished()
        audio?.input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error { throw error }
    }

    enum TeleInput {
        case file(URL)
        case fake(FakeTele)
    }

    // MARK: - Helpers

    private func cutList(_ doc: SwitchDocument, live: Bool) -> [(t: Double, camera: CameraRole)] {
        doc.switches.map { (live ? $0.detectedAt : $0.t, $0.camera) }.sorted { $0.0 < $1.0 }
    }

    private func cameraAt(_ t: Double, cuts: [(t: Double, camera: CameraRole)], initial: CameraRole) -> CameraRole {
        var cam = initial
        for cut in cuts { if cut.t <= t { cam = cut.camera } else { break } }
        return cam
    }

    private func fit(_ image: CIImage, to size: CGSize) -> CIImage {
        let s = min(size.width / image.extent.width, size.height / image.extent.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let dx = (size.width - scaled.extent.width) / 2 - scaled.extent.minX
        let dy = (size.height - scaled.extent.height) / 2 - scaled.extent.minY
        let centered = scaled.transformed(by: CGAffineTransform(translationX: dx, y: dy))
        return centered.composited(over: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size)))
    }

    private func overlay(on image: CIImage, camera: CameraRole, line: AnalysisLine?, t: Double,
                         justCut: Bool, vetoNear: Bool, size: CGSize) -> CIImage {
        var text = "\(timecode(t))   \(camera.label.uppercased())"
        if let line {
            let f = line.features
            text += String(format: "   %@   motion %.4f  active %.2f  people %d  running %d",
                           line.state == "action" ? "BALL IN PLAY" : "resting",
                           f.wideMotion, f.wideActiveFraction, f.people, f.movers)
        }
        if justCut { text += "   ✂︎ CUT" }
        if vetoNear { text += "   ✕ VETOED FALSE ALARM" }

        guard let generator = CIFilter(name: "CITextImageGenerator") else { return image }
        generator.setValue(text, forKey: "inputText")
        generator.setValue(28, forKey: "inputFontSize")
        generator.setValue(1, forKey: "inputScaleFactor")
        guard let textImage = generator.outputImage else { return image }

        let pad: CGFloat = 12
        let box = CGRect(x: 20, y: 20, width: textImage.extent.width + pad * 2, height: textImage.extent.height + pad * 2)
        let color: CIColor = justCut ? CIColor(red: 1, green: 0.5, blue: 0, alpha: 0.8) : CIColor(red: 0, green: 0, blue: 0, alpha: 0.6)
        let background = CIImage(color: color).cropped(to: box)
        let placedText = textImage.transformed(by: CGAffineTransform(translationX: box.minX + pad, y: box.minY + pad))
        return placedText.composited(over: background.composited(over: image)).cropped(to: CGRect(origin: .zero, size: size))
    }
}

func timecode(_ t: Double) -> String {
    let s = Int(t)
    return String(format: "%d:%02d:%02d.%d", s / 3600, (s / 60) % 60, s % 60, Int((t - Double(s)) * 10))
}

/// Copies the audio track (compressed, untouched) from a file into the writer.
final class AudioPassthrough {
    let input: AVAssetWriterInput
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private var pending: CMSampleBuffer?
    private var done = false

    static func make(url: URL, start: Double, length: Double?) async throws -> AudioPassthrough? {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return nil }
        let hint = try await track.load(.formatDescriptions).first
        return try AudioPassthrough(asset: asset, track: track, hint: hint, start: start, length: length)
    }

    private init(asset: AVAsset, track: AVAssetTrack, hint: CMFormatDescription?, start: Double, length: Double?) throws {
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        if start > 0 || length != nil {
            reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                           duration: length.map { CMTime(seconds: $0, preferredTimescale: 600) } ?? .positiveInfinity)
        }
        input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
        input.expectsMediaDataInRealTime = false
        reader.startReading()
    }

    func append(upTo t: Double) {
        while !done {
            if pending == nil { pending = output.copyNextSampleBuffer() }
            guard let sample = pending else { done = true; return }
            guard sample.presentationTimeStamp.seconds <= t else { return }
            guard input.isReadyForMoreMediaData else { return }
            input.append(sample)
            pending = nil
        }
    }
}
