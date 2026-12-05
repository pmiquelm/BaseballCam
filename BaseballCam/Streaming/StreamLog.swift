import Foundation

/// What happened to the YouTube stream, one JSON line per event, in
/// Files › On My iPhone › BaseballCam › Stream Logs (`stream-YYYY-MM-DD.jsonl`, the phone's date).
/// Written whether or not the phone records, so a stream that didn't work leaves a record: going
/// live, YouTube's answers, the connection, and what YouTube says about the video and the stream key
/// while it runs and when it ends. Stream keys are never written whole (last 4 characters only).
///
/// Each line: `{"at": ISO time, "kind": …, "message": …, …fields}`. While recording, every event
/// also goes into the recording's `events.jsonl` (kind `stream`) through `onEvent`. Any thread.
final class StreamLog {
    static let shared = StreamLog()

    static var folder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Stream Logs", isDirectory: true)
    }

    /// (kind, message), on the main queue.
    var onEvent: ((String, String) -> Void)?

    private let queue = DispatchQueue(label: "StreamLog")
    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let day: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// The last 4 characters of a stream key, enough to tell keys apart.
    static func keyHint(_ key: String) -> String {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return k.isEmpty ? "(none)" : "…" + String(k.suffix(4))
    }

    func write(_ kind: String, _ message: String, _ fields: [String: Any] = [:]) {
        let now = Date()
        print("stream \(kind): \(message) \(fields)")
        queue.async {
            var entry = fields.filter { JSONSerialization.isValidJSONObject([$0.value]) }
            entry["at"] = self.iso.string(from: now)
            entry["kind"] = kind
            entry["message"] = message
            guard var line = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
            line.append(0x0A)
            let folder = Self.folder
            let url = folder.appendingPathComponent("stream-\(self.day.string(from: now)).jsonl")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(line)
                try? handle.close()
            } else {
                try? line.write(to: url)
            }
        }
        if let onEvent { DispatchQueue.main.async { onEvent(kind, message) } }
    }
}
