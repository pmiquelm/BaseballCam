import AuthenticationServices
import CryptoKit
import Foundation
import UIKit

/// Settings › YouTube live › Game titles. Saved with the other settings (the Google sign-in itself
/// goes to the Keychain).
struct YouTubeSettings: Codable, Equatable {
    /// BaseballCam's own Google client (an iOS client in the owner's Google Cloud project).
    /// Not a secret: it only names the app to Google. Anyone can sign in with their own account.
    static let builtInClientID = "928020807436-b3dbl9r9c32v355ht69vh24ujemgk3lb.apps.googleusercontent.com"
    /// Another Google Cloud project's iOS client ID (Settings › Advanced). Empty: the built-in one.
    var clientID = ""
    /// "public", "unlisted" or "private".
    var privacy = "unlisted"
    /// Put under every game.
    var description = ""
    /// The last title used, offered again when there's no better suggestion.
    var lastTitle = ""
    /// A stream key picked by hand in Settings. false: the phone streams to its own key, which the
    /// app creates on the channel (see `YouTubeAccount.ensureStream`).
    var streamKeyByHand = false
    /// A video the app makes gets a thumbnail from the stream itself (a frame with its title and date).
    var autoThumbnail = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            ((try? c.decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
        }
        let d = YouTubeSettings()
        clientID = value(.clientID, d.clientID)
        privacy = value(.privacy, d.privacy)
        description = value(.description, d.description)
        lastTitle = value(.lastTitle, d.lastTitle)
        streamKeyByHand = value(.streamKeyByHand, d.streamKeyByHand)
        autoThumbnail = value(.autoThumbnail, d.autoThumbnail)
    }

    var usesOwnClient: Bool {
        let own = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        return !own.isEmpty && own != Self.builtInClientID
    }

    /// The client ID in use: another project's if one is set, else the built-in one.
    var trimmedClientID: String {
        usesOwnClient ? clientID.trimmingCharacters(in: .whitespacesAndNewlines) : Self.builtInClientID
    }

    /// Google's redirect scheme for an iOS client: the client ID backwards.
    var redirectScheme: String? {
        let suffix = ".apps.googleusercontent.com"
        let id = trimmedClientID
        guard id.hasSuffix(suffix) else { return nil }
        let prefix = String(id.dropLast(suffix.count))
        guard !prefix.isEmpty, prefix.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return nil }
        return "com.googleusercontent.apps." + prefix
    }
}

/// The owner's YouTube channel, through the YouTube Data API: creates a broadcast for each game
/// (title, description, privacy, auto-start), ties it to the stream key the app streams to, and
/// ends it when the stream ends.
///
/// Sign-in is Google's OAuth for installed apps (PKCE, no client secret) in an
/// ASWebAuthenticationSession. The refresh token is kept in the Keychain.
/// Published state is changed on the main queue only.
final class YouTubeAccount: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    enum Status: Equatable {
        case notSetUp
        case signedOut
        case working
        /// Signed in; the channel's name.
        case signedIn(String)
        case failed(String)
    }

    struct LiveStream: Identifiable, Equatable {
        let id: String
        let title: String
        let url: String
        let key: String
        /// The channel's "Default stream key".
        let isDefault: Bool

        /// One of the keys the app makes, one per phone (`ownStreamTitle`).
        var isPhoneKey: Bool { title.hasPrefix(YouTubeAccount.ownStreamPrefix) }
    }

    struct Broadcast: Identifiable, Equatable {
        let id: String
        let title: String
        let start: Date?
        let isLive: Bool
        let boundStreamID: String?

        /// "Tigers vs Bears · Sat 10:00", or "… · live now".
        var label: String {
            if isLive { return "\(title) · live now" }
            guard let start else { return title }
            return "\(title) · \(start.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()))"
        }
    }

    struct APIError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    @Published private(set) var status: Status = .notSetUp
    /// The channel's stream keys (filled after sign-in).
    @Published private(set) var streams: [LiveStream] = []
    /// The channel's games that are live now or scheduled (made in YouTube Studio or by the app).
    @Published private(set) var upcoming: [Broadcast] = []

    var isSignedIn: Bool {
        if case .signedIn = status { return true }
        return false
    }

    private var settings = YouTubeSettings()

    /// The stream key in Settings now (set by AppModel). Main queue.
    var currentStreamKey: () -> String = { "" }
    /// Puts this stream's address and key in Settings, or clears them (nil). Set by AppModel. Main queue.
    var useStream: (LiveStream?) -> Void = { _ in }
    private var accessToken: String?
    private var accessExpiry = Date.distantPast
    private var authSession: ASWebAuthenticationSession?
    private static let keychainAccount = "youtube-refresh-token"
    private static let scope = "https://www.googleapis.com/auth/youtube"
    private static let api = "https://www.googleapis.com/youtube/v3/"
    private static let uploadAPI = "https://www.googleapis.com/upload/youtube/v3/"
    static let ownStreamPrefix = "BaseballCam · "
    /// A creation of this phone's own key in flight, so two callers don't make two. Main queue.
    private var creatingOwnStream: Task<LiveStream?, Never>?

    private var refreshToken: String? {
        get { Keychain.read(account: Self.keychainAccount) }
        set { Keychain.write(newValue ?? "", account: Self.keychainAccount) }
    }

    /// Called with the settings at launch and whenever they change. Main queue.
    func configure(_ new: YouTubeSettings) {
        let clientChanged = new.trimmedClientID != settings.trimmedClientID
        settings = new
        guard clientChanged || status == .notSetUp else { return }
        accessToken = nil
        if new.redirectScheme == nil {
            status = .notSetUp
            streams = []
        } else if refreshToken != nil {
            status = .working
            Task { await self.loadAccount() }
        } else {
            status = .signedOut
        }
    }

    // MARK: - Sign in / out

    func signIn() {
        guard let scheme = settings.redirectScheme else { status = .notSetUp; return }
        let verifier = Self.randomURLSafe(32)
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = Self.randomURLSafe(16)
        let redirect = scheme + ":/oauth2redirect"
        var c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        c.queryItems = [
            URLQueryItem(name: "client_id", value: settings.trimmedClientID),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: Self.scope),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "prompt", value: "consent"),
        ]
        guard let url = c.url else { return }
        status = .working
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { [weak self] callback, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.authSession = nil
                if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    self.status = .signedOut
                    return
                }
                let items = callback.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
                let get = { (name: String) in items.first { $0.name == name }?.value }
                guard error == nil, get("state") == state, let code = get("code") else {
                    let reason = get("error") ?? error?.localizedDescription ?? "no answer from Google"
                    self.status = .failed("Sign-in failed: \(reason)")
                    return
                }
                Task { await self.finishSignIn(code: code, verifier: verifier, redirect: redirect) }
            }
        }
        session.presentationContextProvider = self
        authSession = session
        if !session.start() {
            authSession = nil
            status = .failed("Couldn't open the Google sign-in page.")
        }
    }

    func signOut() {
        if let token = refreshToken {
            var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Self.form(["token": token])
            URLSession.shared.dataTask(with: request).resume()
        }
        refreshToken = nil
        accessToken = nil
        streams = []
        upcoming = []
        // The key belongs to the channel just signed out of: never stream there by accident.
        useStream(nil)
        status = settings.redirectScheme == nil ? .notSetUp : .signedOut
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first ?? ASPresentationAnchor()
    }

    private func finishSignIn(code: String, verifier: String, redirect: String) async {
        do {
            let json = try await tokenRequest([
                "code": code,
                "client_id": settings.trimmedClientID,
                "redirect_uri": redirect,
                "grant_type": "authorization_code",
                "code_verifier": verifier,
            ])
            guard let refresh = json["refresh_token"] as? String else {
                throw APIError(message: "Google didn't return a long-term sign-in. Try again.")
            }
            await MainActor.run { self.refreshToken = refresh }
            store(json)
            await loadAccount()
        } catch {
            await setStatus(.failed("Sign-in failed: \(error.localizedDescription)"))
        }
    }

    /// Channel name and stream keys.
    func loadAccount() async {
        do {
            let channels = try await call("GET", "channels", query: ["part": "snippet", "mine": "true"])
            let items = channels["items"] as? [[String: Any]] ?? []
            guard let snippet = items.first?["snippet"] as? [String: Any] else {
                throw APIError(message: "This Google account has no YouTube channel.")
            }
            let name = snippet["title"] as? String ?? "YouTube"
            let list = try await fetchStreams()
            await MainActor.run { self.streams = list }
            // A key left over from another channel (or none yet) becomes this channel's default.
            _ = await ensureStream(in: list)
            await MainActor.run { self.status = .signedIn(name) }
            await loadUpcoming()
        } catch {
            if refreshToken == nil {
                await setStatus(.signedOut)
            } else {
                await setStatus(.failed(error.localizedDescription))
            }
        }
    }

    private func fetchStreams() async throws -> [LiveStream] {
        let json = try await call("GET", "liveStreams", query: ["part": "snippet,cdn", "mine": "true", "maxResults": "50"])
        let items = json["items"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            guard let id = item["id"] as? String,
                  let cdn = item["cdn"] as? [String: Any],
                  let ingestion = cdn["ingestionInfo"] as? [String: Any],
                  let key = ingestion["streamName"] as? String, !key.isEmpty
            else { return nil }
            let snippet = item["snippet"] as? [String: Any]
            let title = snippet?["title"] as? String ?? "Stream key"
            let url = ingestion["ingestionAddress"] as? String ?? "rtmp://a.rtmp.youtube.com/live2"
            return LiveStream(id: id, title: title, url: url, key: key,
                              isDefault: snippet?["isDefaultStream"] as? Bool ?? false)
        }
    }

    /// The channel's default stream key: marked as default, else named so, else the first.
    static func defaultStream(in list: [LiveStream]) -> LiveStream? {
        list.first(where: \.isDefault)
            ?? list.first(where: { $0.title.localizedCaseInsensitiveContains("default") })
            ?? list.first
    }

    /// This phone's own key on the channel: "BaseballCam · iPhone · 3F2A9C", from the app's
    /// identifier for this device. It changes when the app is deleted and installed again (a new key is
    /// then made) and on a phone restored from another one's backup, so two phones never share one.
    /// nil if iOS hasn't given the identifier yet. Main queue.
    @MainActor static var ownStreamTitle: String? {
        guard let id = UIDevice.current.identifierForVendor?.uuidString else { return nil }
        return ownStreamPrefix + UIDevice.current.model + " · " + String(id.replacingOccurrences(of: "-", with: "").prefix(6))
    }

    /// Puts the key this phone streams to in Settings and returns it:
    /// - a key picked by hand in Settings, while it's still one of this channel's;
    /// - otherwise the phone's own key (`ownStreamTitle`), made on the channel the first time. Each phone
    ///   having its own means several phones can stream different games of the channel at once, and
    ///   picking a game on one phone never touches the games waiting on another's key (see `prepare`);
    /// - if that can't be made, the channel's default, as before.
    /// nil: the channel has no stream key and none could be made.
    private func ensureStream(in list: [LiveStream]) async -> LiveStream? {
        let (key, byHand, title) = await MainActor.run { (self.currentStreamKey(), self.settings.streamKeyByHand, Self.ownStreamTitle) }
        if byHand, let match = list.first(where: { $0.key == key }) { return match }
        var pick = title.flatMap { t in list.first(where: { $0.title == t }) }
        if pick == nil, let title {
            pick = await createOwnStream(title: title)
        }
        if pick == nil { pick = Self.defaultStream(in: list) }
        if let pick, pick.key != key {
            await MainActor.run { self.useStream(pick) }
        }
        return pick
    }

    /// Makes this phone's own stream key on the channel (once, even if asked twice at the same time).
    private func createOwnStream(title: String) async -> LiveStream? {
        let task = await MainActor.run { () -> Task<LiveStream?, Never> in
            if let running = self.creatingOwnStream { return running }
            let task = Task { () -> LiveStream? in
                let body: [String: Any] = [
                    "snippet": [
                        "title": title,
                        "description": "Made by BaseballCam for one phone. Each phone streams to its own key.",
                    ],
                    "cdn": ["ingestionType": "rtmp", "resolution": "variable", "frameRate": "variable"],
                    "contentDetails": ["isReusable": true],
                ]
                guard (try? await self.call("POST", "liveStreams", query: ["part": "snippet,cdn,contentDetails"], body: body)) != nil,
                      let list = try? await self.fetchStreams()
                else { return nil }
                await MainActor.run { self.streams = list }
                return list.first(where: { $0.title == title })
            }
            self.creatingOwnStream = task
            return task
        }
        let result = await task.value
        await MainActor.run { self.creatingOwnStream = nil }
        return result
    }

    /// Settings › Stream key › Automatic: back to this phone's own key.
    func useOwnStream() {
        Task {
            guard let list = try? await fetchStreams() else { return }
            await MainActor.run { self.streams = list }
            _ = await ensureStream(in: list)
        }
    }

    // MARK: - Broadcasts

    /// Creates the game's broadcast and gets it ready on the channel's stream key (see `prepare`). Returns its id.
    func createBroadcast(title: String, start: Date) async throws -> String {
        let stream = try await channelStream()
        // YouTube doesn't accept < or > in titles, and cuts them at 100 characters.
        var clean = title.replacingOccurrences(of: "<", with: "").replacingOccurrences(of: ">", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty { clean = "Baseball" }
        clean = String(clean.prefix(100))
        let description = String(settings.description.replacingOccurrences(of: "<", with: "")
            .replacingOccurrences(of: ">", with: "").prefix(5000))
        let when = max(start, Date().addingTimeInterval(60))
        let body: [String: Any] = [
            "snippet": [
                "title": clean,
                "description": description,
                "scheduledStartTime": ISO8601DateFormatter().string(from: when),
            ],
            "status": [
                "privacyStatus": settings.privacy,
                "selfDeclaredMadeForKids": false,
            ] as [String: Any],
            "contentDetails": [
                "enableAutoStart": true,
                "enableAutoStop": false,
            ],
        ]
        let created = try await call("POST", "liveBroadcasts", query: ["part": "snippet,status,contentDetails"], body: body)
        guard let id = created["id"] as? String else { throw APIError(message: "YouTube didn't create the broadcast.") }
        do {
            try await prepare(id, on: stream)
        } catch {
            await delete(id)
            throw error
        }
        await loadUpcoming()
        return id
    }

    /// Gets a broadcast made in YouTube Studio (or by the app) ready for this phone's stream:
    /// tied to this phone's stream key (see `ensureStream`), auto-start on, auto-stop off (a dropped connection would end the game).
    /// Any other upcoming broadcast tied to the same key is untied, so YouTube can't start the wrong
    /// game of a double-header. Other phones' games are on their own keys, so they're never touched.
    /// Refused if another phone is streaming to this game right now.
    func prepare(_ id: String) async throws {
        let stream = try await channelStream()
        try await prepare(id, on: stream)
        await loadUpcoming()
    }

    private func prepare(_ id: String, on stream: LiveStream) async throws {
        let json = try await call("GET", "liveBroadcasts", query: ["part": "contentDetails,status", "id": id])
        guard let item = (json["items"] as? [[String: Any]])?.first else {
            throw APIError(message: "That YouTube video no longer exists.")
        }
        var details = item["contentDetails"] as? [String: Any] ?? [:]
        let lifecycle = (item["status"] as? [String: Any])?["lifeCycleStatus"] as? String ?? ""
        if lifecycle == "complete" || lifecycle == "revoked" {
            throw APIError(message: "That YouTube video has already ended.")
        }
        let live = lifecycle == "live" || lifecycle == "liveStarting" || lifecycle == "testing"
        StreamLog.shared.write("prepare", "video \(id) is \(lifecycle), tying it to \(stream.title)", [
            "video": id, "lifecycle": lifecycle, "boundStream": details["boundStreamId"] as? String ?? "",
            "stream": stream.id, "key": StreamLog.keyHint(stream.key),
            "monitorStream": (details["monitorStream"] as? [String: Any])?["enableMonitorStream"] as? Bool ?? false,
        ])

        // Picked on two phones by mistake: moving the game to this phone's key would cut the other one off.
        if let bound = details["boundStreamId"] as? String, bound != stream.id, await isReceiving(bound) {
            throw APIError(message: "Another phone is streaming to that game right now. Pick a different game, or end the stream on the other phone first.")
        }

        if details["boundStreamId"] as? String != stream.id && !live {
            _ = try await call("POST", "liveBroadcasts/bind", query: ["id": id, "streamId": stream.id, "part": "id,contentDetails"])
        }
        if !live && (details["enableAutoStart"] as? Bool != true || details["enableAutoStop"] as? Bool != false) {
            // An update replaces the whole part: send everything back, changing only these two.
            details["enableAutoStart"] = true
            details["enableAutoStop"] = false
            details["boundStreamId"] = nil
            details["boundStreamLastUpdateTimeMs"] = nil
            if details["monitorStream"] == nil {
                details["monitorStream"] = ["enableMonitorStream": false, "broadcastStreamDelayMs": 0] as [String: Any]
            }
            _ = try await call("PUT", "liveBroadcasts", query: ["part": "contentDetails"],
                               body: ["id": id, "contentDetails": details])
        }

        // Untie the other games waiting on this key.
        let others = try await listBroadcasts(status: "upcoming")
        for other in others where other.id != id && other.boundStreamID == stream.id {
            _ = try? await call("POST", "liveBroadcasts/bind", query: ["id": other.id, "part": "id,contentDetails"])
        }
    }

    /// Whether video is arriving on this stream key now.
    private func isReceiving(_ streamID: String) async -> Bool {
        guard let json = try? await call("GET", "liveStreams", query: ["part": "status", "id": streamID]),
              let item = (json["items"] as? [[String: Any]])?.first,
              let status = (item["status"] as? [String: Any])?["streamStatus"] as? String
        else { return false }
        return status == "active"
    }

    /// Ends a broadcast that went live. One that never went live is deleted if the app made it
    /// (`deleteIfUnused`), and left alone otherwise. Errors are ignored.
    func end(_ id: String, deleteIfUnused: Bool) async {
        do {
            let json = try await call("GET", "liveBroadcasts", query: ["part": "status", "id": id])
            let item = (json["items"] as? [[String: Any]])?.first
            let lifecycle = (item?["status"] as? [String: Any])?["lifeCycleStatus"] as? String
            let neverLive = lifecycle == "created" || lifecycle == "ready"
            StreamLog.shared.write("end", "video \(id) was \(lifecycle ?? "not found")"
                + (neverLive ? (deleteIfUnused ? ": it never went live, deleting it" : ": it never went live, leaving it") : ""),
                ["video": id, "lifecycle": lifecycle ?? ""])
            switch lifecycle {
            case "live", "testing":
                _ = try await call("POST", "liveBroadcasts/transition",
                                   query: ["broadcastStatus": "complete", "id": id, "part": "status"])
            case "created", "ready":
                if deleteIfUnused { await delete(id) }
            default:
                break
            }
        } catch {
            StreamLog.shared.write("end", "couldn't check video \(id): \(error.localizedDescription)", ["video": id])
        }
        await loadUpcoming()
    }

    /// What YouTube says about a video and the stream key it's tied to, for the stream log and to
    /// warn when the video doesn't start: its lifecycle (created, ready, testing, liveStarting, live,
    /// complete), the key's status (inactive, active, …) and health (good, ok, bad, noData), and
    /// the first configuration issue YouTube reports, if any.
    struct VideoState {
        var lifecycle: String
        var streamStatus: String
        var health: String
        var issue: String
        var key: String
    }

    func videoState(_ id: String) async throws -> VideoState {
        let json = try await call("GET", "liveBroadcasts", query: ["part": "status,contentDetails", "id": id])
        guard let item = (json["items"] as? [[String: Any]])?.first else {
            return VideoState(lifecycle: "deleted", streamStatus: "", health: "", issue: "", key: "")
        }
        let lifecycle = (item["status"] as? [String: Any])?["lifeCycleStatus"] as? String ?? ""
        var state = VideoState(lifecycle: lifecycle, streamStatus: "not tied to a key", health: "", issue: "", key: "")
        guard let bound = (item["contentDetails"] as? [String: Any])?["boundStreamId"] as? String else { return state }
        let streams = try await call("GET", "liveStreams", query: ["part": "status,cdn", "id": bound])
        guard let s = (streams["items"] as? [[String: Any]])?.first else { state.streamStatus = "key not found"; return state }
        let status = s["status"] as? [String: Any] ?? [:]
        let health = status["healthStatus"] as? [String: Any] ?? [:]
        state.streamStatus = status["streamStatus"] as? String ?? ""
        state.health = health["status"] as? String ?? ""
        if let issue = (health["configurationIssues"] as? [[String: Any]])?.first {
            state.issue = [issue["type"] as? String, issue["description"] as? String].compactMap { $0 }.joined(separator: ": ")
        }
        let key = ((s["cdn"] as? [String: Any])?["ingestionInfo"] as? [String: Any])?["streamName"] as? String ?? ""
        state.key = StreamLog.keyHint(key)
        return state
    }

    /// The channel's games that are live now or still to come, live first, then by start time.
    func loadUpcoming() async {
        do {
            let active = try await listBroadcasts(status: "active")
            let upcoming = try await listBroadcasts(status: "upcoming")
            let all = active + upcoming.sorted { ($0.start ?? .distantFuture) < ($1.start ?? .distantFuture) }
            await MainActor.run { self.upcoming = all }
        } catch {}
    }

    private func listBroadcasts(status: String) async throws -> [Broadcast] {
        // broadcastStatus already means "this channel's"; YouTube refuses it together with mine=true.
        let json = try await call("GET", "liveBroadcasts", query: [
            "part": "snippet,contentDetails", "broadcastStatus": status, "broadcastType": "event", "maxResults": "50",
        ])
        let items = json["items"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            let snippet = item["snippet"] as? [String: Any] ?? [:]
            let details = item["contentDetails"] as? [String: Any] ?? [:]
            return Broadcast(id: id,
                             title: snippet["title"] as? String ?? "Untitled",
                             start: Self.date(snippet["scheduledStartTime"] as? String),
                             isLive: status == "active",
                             boundStreamID: details["boundStreamId"] as? String)
        }
    }

    /// The signed-in channel's stream key to use (see `ensureStream`), fetched fresh.
    private func channelStream() async throws -> LiveStream {
        let list = try await fetchStreams()
        await MainActor.run { self.streams = list }
        guard let stream = await ensureStream(in: list) else {
            throw APIError(message: "Couldn't set up a stream key on this channel. In YouTube Studio, open Create › Go live once (live streaming may need turning on), then try again.")
        }
        return stream
    }

    private static func date(_ string: String?) -> Date? {
        guard let string else { return nil }
        let f = ISO8601DateFormatter()
        if let d = f.date(from: string) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: string)
    }

    /// Deletes a broadcast (a cancelled scheduled game). Errors are ignored.
    func delete(_ id: String) async {
        _ = try? await call("DELETE", "liveBroadcasts", query: ["id": id])
    }

    // MARK: - Thumbnails

    /// The video's title on YouTube.
    func title(of id: String) async throws -> String {
        let json = try await call("GET", "liveBroadcasts", query: ["part": "snippet", "id": id])
        let item = (json["items"] as? [[String: Any]])?.first
        return (item?["snippet"] as? [String: Any])?["title"] as? String ?? ""
    }

    /// Sets the video's thumbnail (a JPEG under 2 MB). YouTube refuses it if the channel can't use
    /// custom thumbnails yet (it needs a verified phone number in YouTube Studio).
    func setThumbnail(_ id: String, jpeg: Data) async throws {
        _ = try await call("POST", "thumbnails/set", query: ["videoId": id, "uploadType": "media"],
                           upload: (jpeg, "image/jpeg"))
    }

    // MARK: - HTTP

    private func call(_ method: String, _ path: String, query: [String: String], body: [String: Any]? = nil,
                      upload: (data: Data, type: String)? = nil) async throws -> [String: Any] {
        let token = try await validAccessToken()
        var c = URLComponents(string: (upload == nil ? Self.api : Self.uploadAPI) + path)!
        c.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        var request = URLRequest(url: c.url!)
        request.httpMethod = method
        request.timeoutInterval = upload == nil ? 20 : 60
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        if let upload {
            request.setValue(upload.type, forHTTPHeaderField: "Content-Type")
            request.httpBody = upload.data
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(code) else {
            let error = json["error"] as? [String: Any]
            let message = error?["message"] as? String ?? "HTTP \(code)"
            let reason = (error?["errors"] as? [[String: Any]])?.first?["reason"] as? String ?? ""
            StreamLog.shared.write("youtube-error", "\(method) \(path): \(message)", ["http": code, "reason": reason])
            throw APIError(message: "YouTube: \(message)")
        }
        return json
    }

    private func validAccessToken() async throws -> String {
        let cached: String? = await MainActor.run {
            self.accessExpiry > Date().addingTimeInterval(60) ? self.accessToken : nil
        }
        if let cached { return cached }
        guard let refresh = await MainActor.run(body: { self.refreshToken }) else {
            throw APIError(message: "Sign in with Google in Settings › YouTube live.")
        }
        do {
            let json = try await tokenRequest([
                "client_id": settings.trimmedClientID,
                "refresh_token": refresh,
                "grant_type": "refresh_token",
            ])
            store(json)
            guard let token = json["access_token"] as? String else { throw APIError(message: "Google sign-in failed.") }
            return token
        } catch let error as APIError where error.message.contains("invalid_grant") {
            await MainActor.run {
                self.refreshToken = nil
                self.accessToken = nil
                self.status = .failed("The Google sign-in has expired. Sign in again in Settings › YouTube live.")
            }
            throw APIError(message: "The Google sign-in has expired. Sign in again in Settings › YouTube live.")
        }
    }

    private func tokenRequest(_ fields: [String: String]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.form(fields)
        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            let reason = [json["error"] as? String, json["error_description"] as? String].compactMap { $0 }.joined(separator: ": ")
            throw APIError(message: reason.isEmpty ? "Google sign-in failed." : reason)
        }
        return json
    }

    private func store(_ tokenJSON: [String: Any]) {
        guard let token = tokenJSON["access_token"] as? String else { return }
        let seconds = (tokenJSON["expires_in"] as? Double) ?? Double(tokenJSON["expires_in"] as? Int ?? 3600)
        DispatchQueue.main.async {
            self.accessToken = token
            self.accessExpiry = Date().addingTimeInterval(seconds)
        }
    }

    private func setStatus(_ s: Status) async {
        await MainActor.run { self.status = s }
    }

    private static func form(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return Data(fields.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&").utf8)
    }

    private static func randomURLSafe(_ bytes: Int) -> String {
        var data = Data(count: bytes)
        _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        return base64URL(data)
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
