import Foundation
import Security

struct AppSettings: Codable, Equatable {
    var wideLens: WideLensPreference = .wide
    var cameraSetup: CameraSetup = .dual
    var quality: QualityPreference = .max
    /// Extra digital zoom on top of each lens (1 = none).
    var wideZoom: Double = 1.0
    var teleZoom: Double = 1.0
    var director = DirectorConfig()
    /// The director that decides once per pitch (PitchDirector, FieldSight) takes the old one's place. Off until a phone has shown that it works.
    var cutByPitch = false
    /// Stream key is NOT stored here (it goes to the Keychain).
    var stream = StreamSettings()
    /// Google sign-in and per-game titles for the stream.
    var youtube = YouTubeSettings()
    var radar = RadarSettings()
    /// The live score from PitchTracker, drawn on the stream.
    var liveScore = LiveScoreSettings()
    var thermal = ThermalGovernor.Settings()
    var schedule = ScheduleSettings()
    /// Record to the external drive folder chosen in Settings (falls back to the iPhone if it's not plugged in).
    var recordToDrive = false

    init() {}

    /// Tolerant decoding: a missing or changed section falls back to its defaults instead of
    /// wiping all saved settings when a new version adds fields.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            ((try? c.decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
        }
        let d = AppSettings.defaults
        wideLens = value(.wideLens, d.wideLens)
        cameraSetup = value(.cameraSetup, d.cameraSetup)
        quality = value(.quality, d.quality)
        wideZoom = value(.wideZoom, d.wideZoom)
        teleZoom = value(.teleZoom, d.teleZoom)
        director = value(.director, d.director)
        cutByPitch = value(.cutByPitch, d.cutByPitch)
        stream = value(.stream, d.stream)
        youtube = value(.youtube, d.youtube)
        radar = value(.radar, d.radar)
        liveScore = value(.liveScore, d.liveScore)
        thermal = value(.thermal, d.thermal)
        schedule = value(.schedule, d.schedule)
        recordToDrive = value(.recordToDrive, d.recordToDrive)
    }

    private static let defaults = AppSettings()

    private static let defaultsKey = "BaseballCam.settings.v1"
    private static let keychainAccount = "youtube-stream-key"

    static func load() -> AppSettings {
        var settings = AppSettings()
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            settings = decoded
        }
        settings.stream.streamKey = Keychain.read(account: keychainAccount) ?? ""
        return settings
    }

    func save() {
        var copy = self
        copy.stream.streamKey = ""
        if let data = try? JSONEncoder().encode(copy) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
        Keychain.write(stream.streamKey, account: Self.keychainAccount)
    }
}

enum Keychain {
    private static let service = "BaseballCam"

    static func read(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ value: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var add = query
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }
}
