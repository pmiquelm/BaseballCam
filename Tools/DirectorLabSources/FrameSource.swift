import AVFoundation
import CoreImage

/// Reads a video file frame by frame as upright, downscaled CIImages.
final class FrameSource {
    let url: URL
    let fps: Double
    let duration: Double
    /// Size of the images returned (after rotation and downscaling).
    let size: CGSize
    let hasAudio: Bool

    private let reader: AVAssetReader?
    private let output: AVAssetReaderTrackOutput?
    /// A stream window read through ffmpeg instead of a file (see StreamSource.swift).
    private let stream: StreamPipe?
    private let orientation: CGImagePropertyOrientation
    private let scale: CGFloat

    static func open(_ url: URL, start: Double = 0, length: Double? = nil, maxWidth: CGFloat = 1920) async throws -> FrameSource {
        if let window = StreamWindow.parse(url) {
            return FrameSource(url: url, window: window,
                               stream: try StreamPipe(window, start: start, length: length, maxWidth: maxWidth))
        }
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw LabError("\(url.lastPathComponent) has no video track")
        }
        let (transform, naturalSize, nominalFPS) = try await track.load(.preferredTransform, .naturalSize, .nominalFrameRate)
        let duration = try await asset.load(.duration).seconds
        let hasAudio = !(try await asset.loadTracks(withMediaType: .audio)).isEmpty
        return try FrameSource(url: url, asset: asset, track: track, transform: transform, naturalSize: naturalSize,
                               fps: Double(nominalFPS), duration: duration, hasAudio: hasAudio,
                               start: start, length: length, maxWidth: maxWidth)
    }

    private init(url: URL, window: StreamWindow, stream: StreamPipe) {
        self.url = url
        fps = stream.fps
        duration = window.length
        hasAudio = false
        size = CGSize(width: stream.width, height: stream.height)
        orientation = .up
        scale = 1  // ffmpeg already scaled to maxWidth
        reader = nil
        output = nil
        self.stream = stream
    }

    private init(url: URL, asset: AVAsset, track: AVAssetTrack, transform: CGAffineTransform, naturalSize: CGSize,
                 fps: Double, duration: Double, hasAudio: Bool, start: Double, length: Double?, maxWidth: CGFloat) throws {
        self.url = url
        self.fps = fps > 0 ? fps : 30
        self.duration = duration
        self.hasAudio = hasAudio

        // iPhone videos store rotation as a transform; turn it into an EXIF-style orientation.
        let angle = atan2(transform.b, transform.a) * 180 / .pi
        switch Int(angle.rounded()) {
        case 90: orientation = .right
        case -90: orientation = .left
        case 180, -180: orientation = .down
        default: orientation = .up
        }
        let rotated = (orientation == .left || orientation == .right)
            ? CGSize(width: naturalSize.height, height: naturalSize.width) : naturalSize
        scale = min(1, maxWidth / rotated.width)
        size = CGSize(width: (rotated.width * scale).rounded(), height: (rotated.height * scale).rounded())

        stream = nil
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        if start > 0 || length != nil {
            reader.timeRange = CMTimeRange(
                start: CMTime(seconds: start, preferredTimescale: 600),
                duration: length.map { CMTime(seconds: $0, preferredTimescale: 600) } ?? .positiveInfinity
            )
        }
        guard reader.startReading() else {
            throw LabError("Cannot read \(url.lastPathComponent): \(reader.error?.localizedDescription ?? "unknown error")")
        }
        self.reader = reader
        self.output = output
    }

    /// Next frame: presentation time (seconds, file timeline) and upright image with origin at (0,0).
    func next() -> (t: Double, image: CIImage)? {
        // Decoding and wrapping a frame creates autoreleased objects that keep the decoded frame alive.
        // DirectorLab's main loop never drains an outer pool, so without this pool every frame of the video
        // stayed in memory (tens of GB for a game). The returned image keeps only the frame the caller uses.
        autoreleasepool {
            if let stream {
                guard let frame = stream.next() else { return nil }
                return (frame.t, CIImage(cvPixelBuffer: frame.buffer))
            }
            guard let sample = output?.copyNextSampleBuffer(), let pixelBuffer = sample.imageBuffer else { return nil }
            var image = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)
            if scale < 1 { image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
            image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
            return (sample.presentationTimeStamp.seconds, image)
        }
    }
}

/// One file of a camera's recording and where it sits on the shared timeline.
struct SegmentRef {
    var url: URL
    /// Timeline time of the file's local time 0.
    var start: Double
}

/// A camera's recording as a list of files (a new file starts whenever the app changed the
/// camera's resolution because the phone got hot). A plain video is a one-file sequence.
typealias VideoSequence = [SegmentRef]

func singleFile(_ url: URL) -> VideoSequence { [SegmentRef(url: url, start: 0)] }

/// Reads a VideoSequence as one continuous video on the shared timeline.
final class SegmentedSource {
    let url: URL
    let fps: Double
    let duration: Double
    /// Size of the first file's frames (later files may be smaller; consumers scale per frame).
    let size: CGSize

    private var sources: [(source: FrameSource, offset: Double)]
    private var index = 0

    static func open(_ sequence: VideoSequence, start: Double = 0, length: Double? = nil,
                     maxWidth: CGFloat = 1920) async throws -> SegmentedSource {
        guard !sequence.isEmpty else { throw LabError("empty video sequence") }
        let sorted = sequence.sorted { $0.start < $1.start }
        let end = length.map { start + $0 }
        var sources: [(FrameSource, Double)] = []
        var totalDuration = 0.0
        for (i, segment) in sorted.enumerated() {
            let nextStart = i + 1 < sorted.count ? sorted[i + 1].start : Double.infinity
            // Skip files entirely outside the requested range.
            if nextStart <= start { continue }
            if let end, segment.start >= end { break }
            let localStart = max(0, start - segment.start)
            let localLength = end.map { max(0, $0 - segment.start - localStart) }
            let source = try await FrameSource.open(segment.url, start: localStart, length: localLength, maxWidth: maxWidth)
            sources.append((source, segment.start))
            totalDuration = max(totalDuration, segment.start + source.duration)
        }
        guard let first = sources.first?.0 else { throw LabError("nothing to read in the requested time range") }
        return SegmentedSource(url: sorted[0].url, fps: first.fps, duration: totalDuration, size: first.size, sources: sources)
    }

    private init(url: URL, fps: Double, duration: Double, size: CGSize, sources: [(FrameSource, Double)]) {
        self.url = url
        self.fps = fps
        self.duration = duration
        self.size = size
        self.sources = sources.map { (source: $0.0, offset: $0.1) }
    }

    func next() -> (t: Double, image: CIImage)? {
        while index < sources.count {
            if let frame = sources[index].source.next() {
                return (frame.t + sources[index].offset, frame.image)
            }
            index += 1
        }
        return nil
    }
}

/// Keeps a second video (the real tele file) in step with the wide timeline.
final class SyncedSource {
    private let source: SegmentedSource
    private var current: (t: Double, image: CIImage)?
    private var upcoming: (t: Double, image: CIImage)?
    private var finished = false

    init(_ source: SegmentedSource) { self.source = source }

    /// Latest frame at or before `t`.
    func image(at t: Double) -> CIImage? {
        if upcoming == nil && !finished { upcoming = source.next(); finished = upcoming == nil }
        while let up = upcoming, up.t <= t + 0.001 {
            current = up
            upcoming = source.next()
            if upcoming == nil { finished = true }
        }
        return current?.image ?? upcoming?.image
    }
}

/// Renders CIImages into NV12 pixel buffers for Vision / motion analysis.
final class AnalysisRenderer {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private var poolSize: CGSize = .zero

    func pixelBuffer(from image: CIImage) -> CVPixelBuffer? {
        let size = image.extent.size
        if pool == nil || poolSize != size {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
            poolSize = size
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { return nil }
        context.render(image, to: buffer)
        return buffer
    }
}

/// Simulated zoom camera: a crop of the wide frame (normalised rect, top-left origin).
struct FakeTele {
    var rect: CGRect

    /// Default: the middle quarter of the frame, a bit above centre (pitcher's mound seen from behind the plate).
    static let `default` = FakeTele(rect: CGRect(x: 0.375, y: 0.30, width: 0.25, height: 0.25))

    init(rect: CGRect) { self.rect = rect }

    init(parsing string: String) throws {
        let parts = string.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 4 else { throw LabError("--fake-tele expects x,y,w,h (0-1, top-left origin), e.g. 0.375,0.3,0.25,0.25") }
        rect = CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    }

    /// Crops `wide` and scales the crop back up to `outputSize`.
    func image(from wide: CIImage, outputSize: CGSize) -> CIImage {
        let e = wide.extent
        let crop = CGRect(x: e.minX + rect.minX * e.width,
                          y: e.minY + (1 - rect.maxY) * e.height, // CI is bottom-left origin
                          width: rect.width * e.width,
                          height: rect.height * e.height)
        let cropped = wide.cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        let s = max(outputSize.width / crop.width, outputSize.height / crop.height)
        return cropped.transformed(by: CGAffineTransform(scaleX: s, y: s)).cropped(to: CGRect(origin: .zero, size: outputSize))
    }
}

struct LabError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// What the phone's two cameras would give the analyser, made from one video.
enum LabCameras {
    /// The wide camera's frame width (the app records and analyses 1080p).
    static let wideWidth: CGFloat = 1920
    /// Read sources this wide when faking the zoom camera, so its picture has real detail (4K).
    static let sourceWidth: CGFloat = 3840

    /// The wide frame (at most `wideWidth` wide) and, with a fake zoom camera, its picture cut from the
    /// full-resolution frame at the same size: from a 4K video, a crop a quarter wide has twice the wide
    /// frame's detail, like a real zoom lens; from a 1080p one it has none extra.
    static func split(_ full: CIImage, fake: FakeTele?) -> (wide: CIImage, tele: CIImage?) {
        let e = full.extent
        let s = min(1, wideWidth / e.width)
        let wide = full.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY).scaledBy(x: s, y: s))
        let size = CGSize(width: (e.width * s).rounded(), height: (e.height * s).rounded())
        let wideOut = wide.cropped(to: CGRect(origin: .zero, size: size))
        return (wideOut, fake.map { $0.image(from: full, outputSize: size) })
    }

    /// The zoom picture's rough place from a recording's session.json (lens field-of-view ratio; assumes
    /// no extra digital zoom), as the app's starting estimate.
    static func nominalFromSession(_ folder: URL) -> CGRect? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("session.json")),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ratio = info["opticalZoomRatio"] as? Double else { return nil }
        return TeleView.nominalRegion(opticalRatio: ratio, wideZoom: 1, teleZoom: 1)
    }
}
