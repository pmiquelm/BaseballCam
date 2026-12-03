// Reads a window of a streamed video (a direct media URL, e.g. from `yt-dlp -g`) as if it were a file, so
// `analyze`, `export` and `detect` work on a stream without saving the video.
//
// The URL carries the window as a media fragment: https://…/videoplayback?…#t=895,1495 is a 600 s video whose
// time 0 is 895 s into the stream. Tools/Bench/bench.py makes these URLs. ffmpeg decodes the stream and pipes
// raw frames in; the stream is read no faster than playback (STREAM_READRATE, default 1) unless told otherwise.

import CoreImage
import CoreVideo
import Foundation

struct StreamWindow {
    /// The URL without the fragment, as ffmpeg reads it.
    let source: String
    let start: Double
    let length: Double

    /// The window of a `…#t=start,end` http(s) URL, or nil for anything else (files, YouTube page links).
    static func parse(_ url: URL) -> StreamWindow? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let fragment = url.fragment, fragment.hasPrefix("t=") else { return nil }
        let parts = fragment.dropFirst(2).split(separator: ",").compactMap { Double($0) }
        guard parts.count == 2, parts[1] > parts[0] else { return nil }
        var s = url.absoluteString
        if let hash = s.firstIndex(of: "#") { s = String(s[..<hash]) }
        return StreamWindow(source: s, start: parts[0], length: parts[1] - parts[0])
    }

    static func isStream(_ input: String) -> Bool {
        URL(string: input).flatMap(parse) != nil
    }
}

/// A file path, or a stream window URL, as a URL.
func mediaURL(_ input: String) -> URL {
    if StreamWindow.isStream(input), let url = URL(string: input) { return url }
    return URL(fileURLWithPath: (input as NSString).expandingTildeInPath)
}

/// ffmpeg decoding a stream window into NV12 frames on a pipe.
final class StreamPipe {
    let width: Int
    let height: Int
    let fps: Double
    let length: Double
    private let process: Process
    private let stdout: FileHandle
    private let frameBytes: Int
    private let start: Double
    private var index = 0
    private let log = StderrLog()

    /// Starts ffmpeg on `window`, from `start` s into it, for `length` s (nil: to the window's end).
    init(_ window: StreamWindow, start: Double, length: Double?, maxWidth: CGFloat) throws {
        guard let ffmpeg = WebVideo.findTool(["ffmpeg"]) else {
            throw LabError("Reading a stream needs ffmpeg next to directorlab or on PATH")
        }
        let len = min(length ?? .infinity, window.length - start)
        guard len > 0 else { throw LabError("nothing to read in the requested time range") }
        let rate = ProcessInfo.processInfo.environment["STREAM_READRATE"].flatMap(Double.init) ?? 1
        var args = ["-nostdin", "-hide_banner", "-loglevel", "info"]
        if window.source.hasPrefix("http") {
            args += ["-reconnect", "1", "-reconnect_streamed", "1", "-reconnect_on_network_error", "1",
                     "-reconnect_delay_max", "30"]
        }
        if rate > 0 { args += ["-readrate", String(rate)] }
        args += ["-ss", String(format: "%.3f", window.start + start), "-t", String(format: "%.3f", len),
                 "-i", window.source, "-an", "-sn",
                 "-vf", "showinfo,scale='min(iw,\(Int(maxWidth)))':-2:out_range=full,format=nv12",
                 "-f", "rawvideo", "-"]
        process = Process()
        process.executableURL = ffmpeg
        process.arguments = args
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        stdout = out.fileHandleForReading
        self.start = start
        self.length = len

        // The output stream line tells the frame size and rate: "Stream #0:0: Video: rawvideo (NV12 …), nv12(pc…),
        // 1920x1080 […], q=2-31, 746496 kb/s, 29.97 fps, …". Keep draining stderr afterwards so ffmpeg never blocks.
        log.drain(err.fileHandleForReading)
        guard let header = log.waitForOutputStream(timeout: 180) else {
            process.terminate()
            throw LabError("ffmpeg couldn't open the stream (the link may have expired; bench.py fetches a fresh one):\n"
                           + log.tail())
        }
        guard let size = header.firstMatch(#"(\d{2,5})x(\d{2,5})"#), size.count == 3,
              let w = Int(size[1]), let h = Int(size[2]) else {
            process.terminate()
            throw LabError("Couldn't read the frame size from ffmpeg: \(header)")
        }
        width = w
        height = h
        fps = header.firstMatch(#"([\d.]+) fps"#).flatMap { Double($0[1]) } ?? 30
        frameBytes = w * h * 3 / 2
    }

    deinit {
        if process.isRunning { process.terminate() }
    }

    /// Next frame (time in the window's timeline) as an NV12 pixel buffer, or nil at the end.
    func next() -> (t: Double, buffer: CVPixelBuffer)? {
        let data = stdout.readData(ofLength: frameBytes)
        guard data.count == frameBytes else {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            if process.terminationStatus != 0 && index == 0 {
                FileHandle.standardError.write("ffmpeg stopped:\n\(log.tail())\n".data(using: .utf8)!)
            }
            return nil
        }
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, attrs as CFDictionary, &pb)
        guard let buffer = pb else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let src = raw.baseAddress else { return }
            // Plane 0: Y, width x height. Plane 1: interleaved CbCr, width x height/2.
            for (plane, (rows, offset)) in [(height, 0), (height / 2, width * height)].enumerated() {
                guard let dst = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { continue }
                let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                for r in 0..<rows {
                    memcpy(dst + r * stride, src + offset + r * width, width)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        // Each frame's own timestamp (showinfo logs them; 0 = the seek point), else count frames.
        let t = start + (log.nextFrameTime() ?? Double(index) / fps)
        index += 1
        return (t, buffer)
    }
}

/// Collects ffmpeg's stderr on a background thread.
private final class StderrLog {
    private var lines: [String] = []
    private var header: String?
    private let lock = NSCondition()

    func drain(_ handle: FileHandle) {
        Thread.detachNewThread { [self] in
            var pending = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                // ffmpeg ends progress lines with \r: split on both.
                while let i = pending.firstIndex(where: { $0 == 10 || $0 == 13 }) {
                    let line = String(decoding: pending[pending.startIndex..<i], as: UTF8.self)
                    pending.removeSubrange(pending.startIndex...i)
                    add(line)
                }
            }
            lock.lock(); lines.append("(end)"); ended = true; lock.broadcast(); lock.unlock()
        }
    }

    private var sawOutput = false
    private var times: [Double] = []
    private var ended = false

    /// The presentation time of the next frame ffmpeg wrote (showinfo's pts_time), waiting briefly for its log line.
    func nextFrameTime() -> Double? {
        let deadline = Date(timeIntervalSinceNow: 2)
        lock.lock(); defer { lock.unlock() }
        while times.isEmpty && !ended {
            if !lock.wait(until: deadline) { break }
        }
        return times.isEmpty ? nil : times.removeFirst()
    }

    private func add(_ line: String) {
        guard !line.isEmpty else { return }
        if line.contains("Parsed_showinfo"), let r = line.range(of: "pts_time:") {
            let num = line[r.upperBound...].prefix { "0123456789.-".contains($0) }
            lock.lock()
            if let t = Double(num) { times.append(t) }
            lock.broadcast()
            lock.unlock()
            return
        }
        lock.lock()
        lines.append(line)
        if lines.count > 200 { lines.removeFirst(lines.count - 200) }
        if line.hasPrefix("Output #0") { sawOutput = true }
        if sawOutput, header == nil, line.contains("Stream #0:0"), line.contains("rawvideo") { header = line }
        lock.broadcast()
        lock.unlock()
    }

    func waitForOutputStream(timeout: Double) -> String? {
        let deadline = Date(timeIntervalSinceNow: timeout)
        lock.lock(); defer { lock.unlock() }
        while header == nil && lines.last != "(end)" {
            if !lock.wait(until: deadline) { break }
        }
        return header
    }

    func tail() -> String {
        lock.lock(); defer { lock.unlock() }
        return lines.suffix(8).joined(separator: "\n")
    }
}

private extension String {
    /// Capture groups of the first match of `pattern` (index 0 = whole match).
    func firstMatch(_ pattern: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: self, range: NSRange(startIndex..., in: self)) else { return nil }
        return (0..<m.numberOfRanges).map { i in
            Range(m.range(at: i), in: self).map { String(self[$0]) } ?? ""
        }
    }
}
