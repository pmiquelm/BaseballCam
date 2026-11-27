import Foundation

/// One camera switch. All times are seconds on the shared file timeline
/// (t = 0 is the first frame of both wide.mov and tele.mov).
struct SwitchEvent: Codable {
    /// Where the edit should cut. For automatic switches this is back-dated to the
    /// moment the action started (e.g. contact / batter starts running), since the
    /// director only becomes confident a few hundred ms later.
    var t: Double
    /// When the live director actually switched (what the live stream did).
    var detectedAt: Double
    var camera: CameraRole
    var reason: String
    var confidence: Double
    /// "auto" or "manual". In switches.jsonl only, "veto" means the previous auto switch was
    /// cancelled in hindsight (it never appears in switches.json).
    var source: String
}

/// One file of a camera's recording. A camera normally has a single file; a new one starts
/// when its resolution changes (thermal step-down / recovery). `start`/`end` are on the shared
/// timeline: file-local time 0 = timeline time `start`.
struct VideoSegment: Codable {
    var camera: CameraRole
    var file: String
    var start: Double
    /// nil while still recording (or if the app was killed).
    var end: Double?
    var width: Int32
    var height: Int32
}

struct SwitchSegment: Codable {
    var start: Double
    var end: Double
    var camera: CameraRole
}

/// The final switches.json written when a recording stops.
struct SwitchDocument: Codable {
    struct VideoInfo: Codable {
        var width: Int32
        var height: Int32
        var fps: Double
    }

    var version = 1
    var createdAt: Date
    var timebase = "seconds from the first frame of each video file; both files share the same timeline"
    var files: [String: String]
    var video: VideoInfo
    var duration: Double
    var initialCamera: CameraRole
    var switches: [SwitchEvent]
    var segments: [SwitchSegment]
    /// Every video file per camera, in order. Absent in recordings from older versions
    /// (then `files` names the one file per camera).
    var videoSegments: [String: [VideoSegment]]? = nil

    static func segments(initial: CameraRole, switches: [SwitchEvent], duration: Double) -> [SwitchSegment] {
        var result: [SwitchSegment] = []
        var current = initial
        var start = 0.0
        for s in switches.sorted(by: { $0.t < $1.t }) {
            let t = min(max(s.t, 0), duration)
            if s.camera == current { continue }
            if t > start { result.append(SwitchSegment(start: start, end: t, camera: current)) }
            current = s.camera
            start = t
        }
        if duration > start { result.append(SwitchSegment(start: start, end: duration, camera: current)) }
        return result
    }
}

/// Append-only JSON Lines writer (one JSON object per line). Crash-safe: each line
/// is written immediately, so the data survives even if the app dies mid-game.
final class JSONLWriter {
    private let handle: FileHandle?
    private let queue: DispatchQueue
    private let encoder: JSONEncoder

    init(url: URL) {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
        queue = DispatchQueue(label: "baseballcam.jsonl.\(url.lastPathComponent)")
        encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
    }

    func write<T: Encodable>(_ value: T) {
        guard var data = try? encoder.encode(value) else { return }
        data.append(0x0A)
        queue.async { [handle] in
            // The throwing API: the old write(_:) raises an Objective-C exception (a crash)
            // when the file's drive has been unplugged.
            try? handle?.write(contentsOf: data)
        }
    }

    func close() {
        queue.sync { try? handle?.close() }
    }
}
