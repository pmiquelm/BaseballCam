import CoreGraphics
import CoreMedia
import CryptoKit
import Foundation

/// Live score from PitchTracker (Settings › Live score).
struct LiveScoreSettings: Codable, Equatable {
    /// Read the live score and draw it on the stream.
    var enabled = false
    /// The PitchTracker team dashboard link. It carries the sheet script's address and the
    /// read-only viewer key: it can't change anything in the sheet.
    var link = ""
    /// Burn the score into the recorded files too (every frame while a game is live: more heat).
    var showInRecording = false

    init() {}

    /// Tolerant decoding, so a new field doesn't reset the saved link.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            ((try? c.decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
        }
        let d = LiveScoreSettings()
        enabled = value(.enabled, d.enabled)
        link = value(.link, d.link)
        showInRecording = value(.showInRecording, d.showInRecording)
    }
}

/// A PitchTracker team dashboard link, read the same way as `decodeViewerLink` in its js/connect.js:
///   https://<app>/dashboard/#v=<deployment id>.<viewer key>
///   https://<app>/dashboard/#view=<base64url JSON {v: 1, u: <script address>, k: <viewer key>}>
/// or just the part after `v=`. Only exact Apps Script web app addresses are accepted.
struct ViewerLink: Equatable {
    let url: URL
    let key: String

    private static let id = "[A-Za-z0-9_-]{10,200}"
    private static let token = "[A-Za-z0-9_-]{8,200}"

    static func parse(_ input: String) -> ViewerLink? {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if let long = firstGroup("(?:^|[#&?])view=([^&\\s#]+)", in: s) {
            guard let data = base64URLDecode(long),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["v"] as? Int) == 1,
                  let u = json["u"] as? String, isValidScriptURL(u),
                  let k = json["k"] as? String, matches("^\(token)$", k),
                  let url = URL(string: u)
            else { return nil }
            return ViewerLink(url: url, key: k)
        }
        let code: String
        if let short = firstGroup("(?:^|[#&?])v=([^&\\s#]+)", in: s) {
            code = short
        } else if s.contains("#") || s.contains("?") {
            return nil
        } else {
            code = s
        }
        guard let regex = try? NSRegularExpression(pattern: "^(\(id))\\.(\(token))$"),
              let m = regex.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)),
              let idRange = Range(m.range(at: 1), in: code), let keyRange = Range(m.range(at: 2), in: code),
              let url = URL(string: "https://script.google.com/macros/s/\(code[idRange])/exec")
        else { return nil }
        return ViewerLink(url: url, key: String(code[keyRange]))
    }

    /// The sheet code PitchTracker shows in its Settings ("K7Q-X2M"): the first 30 bits of a SHA-256
    /// of the script address. Compare them to be sure this is your sheet.
    var sheetCode: String {
        let digest = Array(SHA256.hash(data: Data(url.absoluteString.utf8)))
        var bits = UInt32(digest[0]) << 24 | UInt32(digest[1]) << 16 | UInt32(digest[2]) << 8 | UInt32(digest[3])
        bits >>= 2
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var out = ""
        for i in 0..<6 { out = String(alphabet[Int((bits >> (5 * UInt32(i))) & 31)]) + out }
        return "\(out.prefix(3))-\(out.suffix(3))"
    }

    private static func isValidScriptURL(_ u: String) -> Bool {
        matches("^https://script\\.google\\.com/macros/s/\(id)/exec$", u)
            || matches("^https://script\\.google\\.com/a/macros/[A-Za-z0-9.-]{1,253}/s/\(id)/exec$", u)
    }

    private static func matches(_ pattern: String, _ s: String) -> Bool {
        s.range(of: pattern, options: .regularExpression) != nil
    }

    private static func firstGroup(_ pattern: String, in s: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }

    private static func base64URLDecode(_ code: String) -> Data? {
        var b64 = code.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        return Data(base64Encoded: b64)
    }
}

/// Reads the live game from PitchTracker's sheet script (`liveState`, with the viewer key) whenever
/// live score is on, and hands each real change to `onChange` with the host time it should appear at.
///
/// Each request tells the script which state this phone already has (`since`) and asks it to hold the
/// request until there's a newer one (`wait`, 20 s). So a tap arrives here right after the script gets
/// it, instead of at the next poll. A script from before that (version < 12) answers at once, and is
/// then asked once a second.
///
/// Each change comes with the host time of the scorer's tap, so `AppModel` can line it up with the
/// pitch (`PitchTiming`) and date it back on the delayed stream. All state is touched on the main queue.
final class LiveScoreClient: ObservableObject {
    enum Status: Equatable {
        case off
        case connecting
        /// Connected, but no live game (or it was turned off, or is old).
        case waiting(String)
        case live
        case failed(String)
    }

    @Published private(set) var status: Status = .off
    /// What's on the graphic now (nil: nothing).
    @Published private(set) var state: ScoreBugState?
    /// A small copy of the graphic for the camera screen.
    @Published private(set) var preview: CGImage?
    /// Seconds from the scorer's tap to this phone, for the last change.
    @Published private(set) var lastDelay: Double?
    /// When the last answer from the script came in.
    @Published private(set) var lastContact: Date?

    /// The YouTube video this phone streams to, and when its second 0 was filmed.
    struct StreamVideo: Equatable {
        var id: String
        var startedAt: Date
    }

    /// Set by `AppModel` while streaming to a YouTube video. Every request then reports it with the
    /// live game's id, and PitchTracker's sheet script links the video to that game on the team
    /// dashboard (written by the scorer's next update: this link can only read). Main queue.
    @Published var streamVideo: StreamVideo? {
        didSet { if streamVideo != oldValue { videoLinked = false } }
    }
    /// The script has linked `streamVideo` to the live game.
    @Published private(set) var videoLinked = false

    /// (state or nil to hide, host time of the scorer's tap if known, host time it arrived, seconds
    /// since the tap). Main queue.
    var onChange: ((ScoreBugState?, Double?, Double, Double?) -> Void)?

    /// A live game counts as over after this long without any message from the scorer.
    static let staleAfter: Double = 45 * 60

    private var link: ViewerLink?
    private var loop: Task<Void, Never>?
    private var lastContent: ScoreBugState?
    /// The pitch speed drawn on `preview`, as on the stream.
    private var previewSpeed: String?
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        // Longer than the script holds a request (`waitSeconds`).
        config.timeoutIntervalForRequest = 40
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: RedirectAsGet(), delegateQueue: nil)
    }()

    /// Starts, stops or re-points the polling. Main queue.
    func configure(_ settings: LiveScoreSettings) {
        let newLink = settings.enabled ? ViewerLink.parse(settings.link) : nil
        if newLink == nil { status = settings.enabled ? .failed("Paste the team dashboard link from PitchTracker") : .off }
        guard newLink != link || (newLink != nil && loop == nil) else { return }
        loop?.cancel()
        loop = nil
        link = newLink
        lastContent = nil
        if state != nil { show(nil) }
        guard let newLink else { return }
        status = .connecting
        loop = Task { [weak self] in
            var since = 0.0  // receivedAt of the newest state seen
            var wait = 0.0   // the first request is answered at once
            while !Task.isCancelled {
                guard let client = self else { return }
                let result = await client.poll(newLink, since: since, wait: wait)
                if let newer = result.since { since = max(since, newer) }
                wait = LiveScoreClient.waitSeconds
                // Straight back to waiting, unless the script can't hold requests or something failed.
                let pause = !result.ok ? 2.0 : result.heldOpen ? 0 : 1.0
                if pause > 0 { try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000)) }
            }
        }
    }

    /// How long the script may hold a request waiting for a newer state.
    static let waitSeconds = 20.0

    /// Asks again right away (Settings › Check now).
    func refresh() {
        guard let link else { return }
        Task { _ = await poll(link, since: 0, wait: 0) }
    }

    private struct Reply: Decodable {
        var ok: Bool
        var version: Int?
        var now: Double?
        var live: ScoreBugState?
        var error: String?
        var videoLinked: Bool?
    }

    /// What `streamVideo` adds to a request: only with a live game to link it to.
    private struct VideoReport: Sendable {
        var id: String
        var startedAt: Double
        var gameId: String
    }

    private func videoReport() -> VideoReport? {
        guard let video = streamVideo, let state, state.off != true, let game = state.gameId, !game.isEmpty else { return nil }
        return VideoReport(id: video.id, startedAt: (video.startedAt.timeIntervalSince1970 * 1000).rounded(), gameId: game)
    }

    private struct PollResult {
        var ok: Bool
        /// receivedAt of the state in the answer.
        var since: Double?
        /// The script held the request (it can): ask again straight away.
        var heldOpen: Bool
    }

    private func poll(_ link: ViewerLink, since: Double, wait: Double) async -> PollResult {
        var request = URLRequest(url: link.url)
        request.httpMethod = "POST"
        // Like the web app: plain text, so Apps Script takes it as is.
        request.setValue("text/plain;charset=utf-8", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["action": "liveState", "key": link.key, "since": since, "wait": wait]
        if let video = await MainActor.run(body: { self.videoReport() }) {
            body["video"] = ["id": video.id, "startedAt": video.startedAt, "gameId": video.gameId]
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let outcome: Result<Reply, Error>
        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw LiveScoreError("The sheet script answered HTTP \(http.statusCode)")
            }
            guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
                throw LiveScoreError("The sheet script sent back a page instead of data. Check the link")
            }
            outcome = .success(reply)
        } catch {
            outcome = .failure(error)
        }
        await MainActor.run {
            guard link == self.link else { return } // re-pointed meanwhile
            self.handle(outcome)
        }
        guard case .success(let reply) = outcome, reply.ok else { return PollResult(ok: false, since: nil, heldOpen: false) }
        return PollResult(ok: true, since: reply.live?.receivedAt, heldOpen: wait > 0 && (reply.version ?? 0) >= 12)
    }

    private func handle(_ outcome: Result<Reply, Error>) {
        let reply: Reply
        switch outcome {
        case .failure(let error):
            // Keep showing the last state: a dropped request shouldn't take the graphic down.
            status = .failed((error as? LiveScoreError)?.message ?? error.localizedDescription)
            return
        case .success(let r):
            reply = r
        }
        lastContact = Date()
        if let linked = reply.videoLinked, let video = streamVideo, linked != videoLinked {
            videoLinked = linked
            if linked { StreamLog.shared.write("dashboard", "video \(video.id) linked to the live game on the team dashboard", ["video": video.id]) }
        }
        guard reply.ok else {
            // A script from before the live score checks the upload token first.
            let message = reply.error == "Wrong token"
                ? "The sheet script is out of date: merge PitchTracker's live score change (it deploys the script)"
                : reply.error ?? "The sheet script refused"
            status = .failed(message)
            return
        }
        guard let live = reply.live else {
            status = .waiting("No live game yet. In PitchTracker, tick Live score on New game (or Live on the stream for Live BP)")
            show(nil)
            return
        }
        if live.off == true {
            status = .waiting("Live score turned off in PitchTracker")
            show(nil)
            return
        }
        if let now = reply.now, let received = live.receivedAt, (now - received) / 1000 > Self.staleAfter {
            status = .waiting("No live game: the last update was over 45 minutes ago")
            show(nil)
            return
        }
        status = .live
        show(live)
    }

    /// Shows the radar's speed on the small copy of the graphic, as the stream does (nil: none).
    /// `AppModel` calls it from its HUD timer. Main queue.
    func setPreviewSpeed(_ speed: String?) {
        guard speed != previewSpeed else { return }
        previewSpeed = speed
        preview = state.flatMap { ScoreBug.cgImage(state: $0, speed: speed, frameHeight: 360) }
    }

    private func show(_ newState: ScoreBugState?) {
        let content = newState?.content
        guard content != lastContent || (newState == nil) != (state == nil) else { return }
        lastContent = content
        let hostNow = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        var delay: Double?
        var tapHost: Double?
        if let changedAt = newState?.changedAt, changedAt > 0 {
            let age = Date().timeIntervalSince1970 - changedAt / 1000
            delay = age
            // A tap "in the future" is clock disagreement between the phones: treat it as just now.
            tapHost = hostNow - max(age, 0)
        }
        state = newState
        preview = newState.flatMap { ScoreBug.cgImage(state: $0, speed: previewSpeed, frameHeight: 360) }
        if let delay, delay >= 0, delay < 120 { lastDelay = delay }
        onChange?(newState, tapHost, hostNow, delay)
    }
}

struct LiveScoreError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// Apps Script answers a web app request with a redirect to the actual reply. Follow it with a
/// plain GET (as browsers do), never re-sending the body.
private final class RedirectAsGet: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url else { completionHandler(nil); return }
        var get = URLRequest(url: url)
        get.httpMethod = "GET"
        completionHandler(get)
    }
}
