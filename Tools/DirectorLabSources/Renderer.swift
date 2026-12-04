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
        /// Debug overlay. The picture is then always the wide camera (what the director watches),
        /// with the zoom shot drawn as a rectangle; without it you get the switched program.
        var overlay = true
        /// Use `detectedAt` instead of the back-dated `t`: what a zero-delay live stream would show.
        var liveTiming = false
        /// How long a pitch speed stays on screen.
        var badgeSeconds: Double = 6
    }

    private let context = CIContext(options: [.cacheIntermediates: false])

    func render(wide wideSequence: VideoSequence, tele: TeleInput, document: SwitchDocument, analysis: [AnalysisLine],
                vetoes: [SwitchEvent], radar: [RadarReading] = [], config: DirectorConfig = DirectorConfig(),
                start: Double, length: Double?, to outputURL: URL,
                options: Options, progress: (Double) -> Void) async throws {
        let wide = try await SegmentedSource.open(wideSequence, start: start, length: length, maxWidth: 3840)
        var teleSource: SyncedSource?
        if case .file(let sequence) = tele, !options.overlay { // the debug view always shows the wide camera
            teleSource = SyncedSource(try await SegmentedSource.open(sequence, start: start, length: length, maxWidth: 3840))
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
        let audio = try await AudioPassthrough.make(sequence: wideSequence, start: start, length: length)
        if let audio { writer.add(audio.input) }

        guard writer.startWriting() else { throw LabError("Cannot write \(outputURL.path): \(String(describing: writer.error))") }
        writer.startSession(atSourceTime: CMTime(seconds: start, preferredTimescale: 600))

        let cuts = cutList(document, live: options.liveTiming)
        let vetoTimes = vetoes.map { options.liveTiming ? $0.detectedAt : $0.t }
        let sortedVetoes = zip(vetoTimes, vetoes).sorted { $0.0 < $1.0 }

        // Overlay: explain each shot once, with the numbers the director saw when it decided.
        var painter: OverlayPainter?
        var explanations: [(headline: String, detail: String)] = []
        if options.overlay {
            var shots: [(start: Double, end: Double, camera: CameraRole)] = []
            var current = document.initialCamera, shotStart = -Double.infinity
            for cut in cuts where cut.camera != current {
                shots.append((shotStart, cut.t, current))
                current = cut.camera
                shotStart = cut.t
            }
            shots.append((shotStart, .infinity, current))
            // Where fit() puts the wide picture in the output frame.
            let s = min(outputSize.width / wide.size.width, outputSize.height / wide.size.height)
            let videoRect = CGRect(x: (outputSize.width - wide.size.width * s) / 2, y: (outputSize.height - wide.size.height * s) / 2,
                                   width: wide.size.width * s, height: wide.size.height * s)
            var crop: CGRect?
            if case .fake(let fake) = tele { crop = fake.rect }
            painter = OverlayPainter(size: outputSize, config: config, timeline: OverlayTimeline(
                shots: shots, cuts: cuts.map { $0.t }, vetoes: vetoTimes, analysis: analysis, liveTiming: options.liveTiming,
                crop: crop, videoRect: videoRect))
            explanations = cuts.map { cut in
                explainSwitch(cut.event, camera: cut.camera, line: lastLine(atOrBefore: cut.event.detectedAt + 1e-6, in: analysis),
                              config: config)
            }
        }
        let startingShot = explainSwitch(nil, camera: document.initialCamera, line: nil, config: config)
        var analysisIndex = 0
        var frameCount = 0
        let radarReadings = radar.sorted { $0.t < $1.t }
        var badgeCache: [String: CIImage] = [:]

        while let frame = wide.next() {
            try autoreleasepool {
                let camera = cameraAt(frame.t, cuts: cuts, initial: document.initialCamera)

                var image: CIImage
                switch painter == nil ? camera : .wide {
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
                        let yOffset = painter?.bottomReserved ?? 0 // stay clear of the debug overlay
                        image = badge.transformed(by: CGAffineTransform(translationX: margin, y: margin + yOffset))
                            .composited(over: image)
                    }
                }

                if let painter {
                    while analysisIndex + 1 < analysis.count, analysis[analysisIndex + 1].t <= frame.t { analysisIndex += 1 }
                    let line = analysis.isEmpty || analysis[analysisIndex].t > frame.t + 0.5 ? nil : analysis[analysisIndex]
                    let cutIndex = cuts.lastIndex { $0.t <= frame.t }
                    let cut = cutIndex.map { cuts[$0] }
                    let reason = cutIndex.map { explanations[$0] } ?? startingShot
                    let veto = sortedVetoes.last { $0.0 <= frame.t }
                    let info = OverlayFrame(
                        t: frame.t, camera: camera, onAirSince: cut?.t ?? start, event: cut?.event,
                        headline: reason.headline, detail: reason.detail, line: line,
                        recentCut: cut.map { (camera: $0.camera, age: frame.t - $0.t) },
                        recentVeto: veto.map { (event: $0.1, age: frame.t - $0.0) })
                    if let layer = painter.image(for: info) {
                        image = layer.composited(over: image).cropped(to: CGRect(origin: .zero, size: outputSize))
                    }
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
        case file(VideoSequence)
        case fake(FakeTele)
    }

    // MARK: - Helpers

    private func cutList(_ doc: SwitchDocument, live: Bool) -> [(t: Double, camera: CameraRole, event: SwitchEvent)] {
        doc.switches.map { (live ? $0.detectedAt : $0.t, $0.camera, $0) }.sorted { $0.0 < $1.0 }
    }

    private func lastLine(atOrBefore t: Double, in lines: [AnalysisLine]) -> AnalysisLine? {
        var lo = 0, hi = lines.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if lines[mid].t <= t { lo = mid + 1 } else { hi = mid }
        }
        return lo > 0 ? lines[lo - 1] : nil
    }

    private func cameraAt(_ t: Double, cuts: [(t: Double, camera: CameraRole, event: SwitchEvent)], initial: CameraRole) -> CameraRole {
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
}

func timecode(_ t: Double) -> String {
    let s = Int(t)
    return String(format: "%d:%02d:%02d.%d", s / 3600, (s / 60) % 60, s % 60, Int((t - Double(s)) * 10))
}

/// Copies the audio track (compressed, untouched) from a sequence of files into the writer,
/// shifting each file's timestamps onto the shared timeline.
final class AudioPassthrough {
    let input: AVAssetWriterInput
    private var parts: [(output: AVAssetReaderTrackOutput, reader: AVAssetReader, offset: Double)]
    private var index = 0
    private var pending: CMSampleBuffer?
    private var done = false

    static func make(sequence: VideoSequence, start: Double, length: Double?) async throws -> AudioPassthrough? {
        let sorted = sequence.sorted { $0.start < $1.start }
        let end = length.map { start + $0 }
        var parts: [(AVAssetReaderTrackOutput, AVAssetReader, Double)] = []
        var hint: CMFormatDescription?
        for (i, segment) in sorted.enumerated() {
            let nextStart = i + 1 < sorted.count ? sorted[i + 1].start : Double.infinity
            if nextStart <= start { continue }
            if let end, segment.start >= end { break }
            if StreamWindow.parse(segment.url) != nil { continue }  // streamed video: rendered without sound
            let asset = AVURLAsset(url: segment.url)
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else { continue }
            if hint == nil { hint = try await track.load(.formatDescriptions).first }
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            reader.add(output)
            let localStart = max(0, start - segment.start)
            let localEnd = min(nextStart, end ?? .infinity) - segment.start
            reader.timeRange = CMTimeRange(
                start: CMTime(seconds: localStart, preferredTimescale: 600),
                duration: localEnd.isFinite ? CMTime(seconds: max(0, localEnd - localStart), preferredTimescale: 600) : .positiveInfinity)
            reader.startReading()
            parts.append((output, reader, segment.start))
        }
        guard !parts.isEmpty else { return nil }
        return AudioPassthrough(parts: parts, hint: hint)
    }

    private init(parts: [(AVAssetReaderTrackOutput, AVAssetReader, Double)], hint: CMFormatDescription?) {
        self.parts = parts.map { (output: $0.0, reader: $0.1, offset: $0.2) }
        input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
        input.expectsMediaDataInRealTime = false
    }

    private func nextSample() -> CMSampleBuffer? {
        while index < parts.count {
            if let sample = parts[index].output.copyNextSampleBuffer() {
                return parts[index].offset == 0 ? sample : shifted(sample, by: parts[index].offset)
            }
            index += 1
        }
        return nil
    }

    private func shifted(_ sample: CMSampleBuffer, by seconds: Double) -> CMSampleBuffer? {
        let offset = CMTime(seconds: seconds, preferredTimescale: 48000)
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: max(count, 1))
        CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count)
        for i in 0..<Int(count) {
            timing[i].presentationTimeStamp = timing[i].presentationTimeStamp + offset
            if timing[i].decodeTimeStamp.isValid { timing[i].decodeTimeStamp = timing[i].decodeTimeStamp + offset }
        }
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: count,
                                              sampleTimingArray: &timing, sampleBufferOut: &out)
        return out
    }

    func append(upTo t: Double) {
        while !done {
            if pending == nil { pending = nextSample() }
            guard let sample = pending else { done = true; return }
            guard sample.presentationTimeStamp.seconds <= t else { return }
            guard input.isReadyForMoreMediaData else { return }
            input.append(sample)
            pending = nil
        }
    }
}
