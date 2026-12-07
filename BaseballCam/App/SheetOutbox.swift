import Foundation

/// Sends this phone's pitch speeds and its stream's YouTube video to PitchTracker's sheet, with the
/// camera code's key: `{action: "camera", key, speeds, video}` (`cameraWrite_` in PitchTracker's
/// Code.gs). That key can write only those two things, and read the live score.
///
/// - **Speeds**: the radar reading `PitchTiming` matched to a pitch from the live score, with that
///   pitch's id (`ScoreBugState.pitchId`, its row in the sheet's Pitches tab). One row per pitch in the
///   PitchSpeeds tab, so sending one twice is harmless.
/// - **Video**: the video this phone streams the live game to, and when its second 0 was filmed. The
///   sheet keeps a game's first video, and the earliest start of the same video.
///
/// Nothing is lost when the network or the script isn't there: everything waits in an outbox on disk
/// (Application Support/sheet-outbox.json), per sheet, until the script confirms it, and is sent again
/// after a failure, a restart or a new code. Main queue.
final class SheetOutbox: ObservableObject {
    struct Speed: Codable, Equatable {
        var pitchId: String
        var gameId: String
        var mph: Double
        /// When the radar read it, ms since 1970.
        var measuredAt: Double
    }

    struct Video: Codable, Equatable {
        var id: String
        /// When the video's second 0 was filmed, ms since 1970.
        var startedAt: Double
        var gameId: String
    }

    /// What waits for one sheet (by its script address).
    private struct Queue: Codable {
        var speeds: [Speed] = []
        var video: Video?
        /// The last video the script confirmed, so it isn't sent again.
        var videoDone: Video?
        var touched = Date()
    }

    enum Status: Equatable {
        /// No camera code (none, or a team dashboard link, which can only read).
        case off
        case idle
        case sending
        case failed(String)
    }

    @Published private(set) var status: Status = .off
    /// Speeds waiting for this sheet.
    @Published private(set) var pending = 0
    /// Speeds the sheet confirmed since the app started.
    @Published private(set) var sent = 0
    @Published private(set) var lastSent: Date?
    /// What the sheet did with the stream's video: "linked", or "kept" (the game already had another
    /// video). Nil until it answered.
    @Published private(set) var videoResult: String?

    /// At most this many speeds per request (the script takes 500).
    static let batch = 200

    private var link: ViewerLink?
    private var queues: [String: Queue] = [:]
    private var inFlight = false
    private var failures = 0
    private var retry: DispatchWorkItem?
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 40
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: RedirectAsGet(), delegateQueue: nil)
    }()

    private static var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("sheet-outbox.json")
    }

    init() {
        if let data = try? Data(contentsOf: Self.fileURL),
           let saved = try? JSONDecoder().decode([String: Queue].self, from: data) {
            // Anything for a sheet this phone hasn't used in 30 days is dropped.
            queues = saved.filter { Date().timeIntervalSince($0.value.touched) < 30 * 86400 }
        }
    }

    /// The link from Settings › Live score: a camera code turns sending on. Main queue.
    func configure(_ newLink: ViewerLink?) {
        let camera = newLink?.isCamera == true ? newLink : nil
        guard camera != link else { return }
        link = camera
        failures = 0
        retry?.cancel()
        videoResult = nil
        status = camera == nil ? .off : .idle
        updatePending()
        send()
    }

    /// A pitch's radar speed. Main queue.
    func addSpeed(_ speed: Speed) {
        guard let key = link?.url.absoluteString else { return }
        var q = queues[key] ?? Queue()
        q.speeds.removeAll { $0.pitchId == speed.pitchId }
        q.speeds.append(speed)
        q.touched = Date()
        queues[key] = q
        save()
        updatePending()
        send()
    }

    /// The stream's video for the live game. Sent once (again only if it changes). Main queue.
    func setVideo(_ video: Video) {
        guard let key = link?.url.absoluteString else { return }
        var q = queues[key] ?? Queue()
        guard q.video != video, q.videoDone != video else { return }
        q.video = video
        q.touched = Date()
        queues[key] = q
        videoResult = nil
        save()
        send()
    }

    /// Tries again now (Settings › Check now).
    func retryNow() {
        failures = 0
        retry?.cancel()
        send()
    }

    private func updatePending() {
        pending = link.flatMap { queues[$0.url.absoluteString]?.speeds.count } ?? 0
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(queues) else { return }
        try? data.write(to: Self.fileURL, options: .atomic)
    }

    private struct Reply: Decodable {
        var ok: Bool
        var version: Int?
        var speeds: Int?
        var skipped: Int?
        var video: String?
        var error: String?
        var code: String?
    }

    private func send() {
        guard !inFlight, let link, let q = queues[link.url.absoluteString], !q.speeds.isEmpty || q.video != nil else {
            if !inFlight, link != nil, status == .sending { status = .idle }
            return
        }
        inFlight = true
        status = .sending
        let speeds = Array(q.speeds.prefix(Self.batch))
        let video = q.video
        var body: [String: Any] = ["action": "camera", "key": link.key]
        body["speeds"] = speeds.map { ["pitchId": $0.pitchId, "gameId": $0.gameId, "mph": $0.mph, "measuredAt": $0.measuredAt] }
        if let video { body["video"] = ["id": video.id, "startedAt": video.startedAt, "gameId": video.gameId] }
        var request = URLRequest(url: link.url)
        request.httpMethod = "POST"
        // Like the web app: plain text, so Apps Script takes it as is.
        request.setValue("text/plain;charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let sending = request
        let session = self.session
        // The outbox lives as long as the app (AppModel owns it), so holding it here is fine.
        Task {
            let outcome: Result<Reply, LiveScoreError>
            do {
                let (data, response) = try await session.data(for: sending)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    throw LiveScoreError("The sheet script answered HTTP \(http.statusCode)")
                }
                guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
                    throw LiveScoreError("The sheet script sent back a page instead of data")
                }
                outcome = .success(reply)
            } catch {
                outcome = .failure((error as? LiveScoreError) ?? LiveScoreError(error.localizedDescription))
            }
            await MainActor.run { self.finish(outcome, link: link, speeds: speeds, video: video) }
        }
    }

    private func finish(_ outcome: Result<Reply, LiveScoreError>, link sentTo: ViewerLink, speeds: [Speed], video: Video?) {
        inFlight = false
        let key = sentTo.url.absoluteString
        switch outcome {
        case .success(let reply) where reply.ok:
            failures = 0
            if var q = queues[key] {
                // Only what was sent: a speed replaced meanwhile goes in the next request.
                q.speeds.removeAll { speeds.contains($0) }
                if let video, q.video == video { q.video = nil; q.videoDone = video }
                queues[key] = q
            }
            save()
            sent += reply.speeds ?? 0
            if !speeds.isEmpty { lastSent = Date() }
            if let video, let result = reply.video, sentTo == link {
                videoResult = result
                StreamLog.shared.write("dashboard", result == "linked" ? "video \(video.id) linked to game \(video.gameId) in the sheet"
                                       : "game \(video.gameId) already has another video in the sheet: kept it", ["video": video.id])
            }
            if let skipped = reply.skipped, skipped > 0 {
                StreamLog.shared.write("sheet", "the sheet skipped \(skipped) item(s) that failed its checks", [:])
            }
            status = .idle
            updatePending()
            send()
        case .success(let reply):
            if reply.code == "bad_key" {
                // A new code is needed: no point asking again until it's pasted.
                status = .failed(reply.error ?? "This camera code has been replaced. Paste the new one")
                return
            }
            // A script from before the camera key takes this for an upload, and wants the token.
            let message = reply.error == "Wrong token" || reply.error == "No rows"
                ? "The sheet script is out of date: merge PitchTracker's camera change (it deploys the script)"
                : reply.error ?? "The sheet script refused"
            failed(message)
        case .failure(let error):
            failed(error.message)
        }
    }

    /// Tries again later: 5 s, 10 s, 20 s… up to 2 minutes.
    private func failed(_ message: String) {
        status = .failed(message)
        failures += 1
        let wait = min(120, 5 * pow(2, Double(min(failures - 1, 5))))
        let work = DispatchWorkItem { [weak self] in self?.send() }
        retry?.cancel()
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }
}
