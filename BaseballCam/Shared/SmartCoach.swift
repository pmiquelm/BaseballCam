import CommonCrypto
import Foundation

/// Bluetooth protocol of the Pocket Radar Smart Coach (SR1100).
///
/// The radar does **not** use iOS Bluetooth pairing (no PIN, nothing in iOS Settings). Instead the app logs in
/// over plain BLE:
///
/// 1. The radar advertises as `SC-…` with manufacturer data (company ID 0xCDAB): a status byte, then a
///    9-byte password.
/// 2. After connecting, the app turns on notifications on FFF1 and writes the password to FFF2.
/// 3. The radar answers with three key-exchange messages (8 bytes each). The app acknowledges each one, and
///    derives an AES-128 session key from the 24 bytes.
/// 4. From then on every 16-byte message, both ways, is AES-128-ECB encrypted with that key. The app sends a
///    status request every second to keep the link alive, and the radar sends each speed it measures.
///
/// Until step 3 completes the radar sends nothing useful, which is why simply subscribing to every
/// characteristic shows no speeds. Worked out from the official Android app by
/// https://github.com/laszlof/python-pocketradar-smartcoach. Pocket Radar's own SDK (partners only) confirms
/// the "encryption handshake".
enum SmartCoach {
    static let serviceUUID = "6E0FFFF0-19C8-039B-B046-B395E3A2A3B4"
    /// Notifications from the radar (key exchange, speeds, status).
    static let notifyUUID = "6E0FFFF1-19C8-039B-B046-B395E3A2A3B4"
    /// Commands to the radar.
    static let commandUUID = "6E0FFFF2-19C8-039B-B046-B395E3A2A3B4"
    static let manufacturerID: UInt16 = 0xCDAB

    struct Advertisement: Equatable {
        /// False while another phone (e.g. the Pocket Radar app) is connected.
        var available: Bool
        var password: [UInt8]
    }

    /// Parses `CBAdvertisementDataManufacturerDataKey` (iOS includes the company ID, little-endian, first).
    static func advertisement(fromManufacturerData data: Data) -> Advertisement? {
        let b = [UInt8](data)
        guard b.count >= 12, UInt16(b[0]) | UInt16(b[1]) << 8 == manufacturerID else { return nil }
        return Advertisement(available: b[2] == 1, password: Array(b[3..<12]))
    }

    static func looksLikeSmartCoach(name: String) -> Bool {
        name.uppercased().hasPrefix("SC-")
    }

    // MARK: - Messages (16 bytes; byte 2 = type, byte 3 = subtype)

    static func message(_ type: UInt8, _ sub: UInt8) -> [UInt8] {
        var m = [UInt8](repeating: 0, count: 16)
        m[2] = type
        m[3] = sub
        return m
    }

    static func passwordCommand(_ password: [UInt8]) -> [UInt8] {
        var m = message(37, 0)
        for i in 0..<9 { m[5 + i] = i < password.count ? password[i] : 0x11 }
        return m
    }

    static let statusRequest = message(1, 0)
    static let radarOn = message(3, 1)
    static let radarOff = message(3, 2)

    // MARK: - Crypto

    static func aes(_ block: [UInt8], key: [UInt8], decrypt: Bool) -> [UInt8]? {
        guard block.count == 16, key.count == 16 else { return nil }
        var out = [UInt8](repeating: 0, count: 16)
        var moved = 0
        let status = CCCrypt(CCOperation(decrypt ? kCCDecrypt : kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                             CCOptions(kCCOptionECBMode), key, 16, nil, block, 16, &out, 16, &moved)
        return status == kCCSuccess && moved == 16 ? out : nil
    }

    private static let feistelKey: [UInt8] = hex("808cee9e8a3a5788a2d761138ee79575")
    private static let magic: [UInt8] = hex("c5b91fca8103b1cf")

    /// The session key from the 24 key-exchange bytes: a 3-branch Feistel network with AES-128 as the round
    /// function (12 rounds). `valid` is the radar's built-in integrity check.
    static func sessionKey(fromCipher cipher: [UInt8]) -> (key: [UInt8], valid: Bool)? {
        guard cipher.count == 24 else { return nil }
        var active = Array(cipher[0..<8])
        var right = Array(cipher[8..<16])
        var left = Array(cipher[16..<24])
        for c in stride(from: 5, through: 0, by: -1) {
            for (tweak, useLeft) in [(UInt8(2 * c + 2), true), (UInt8(2 * c + 1), false)] {
                var block = active + (useLeft ? left : right)
                block[7] ^= tweak
                guard let d = aes(block, key: feistelKey, decrypt: true) else { return nil }
                active = Array(d[0..<8])
                if useLeft { left = Array(d[8..<16]) } else { right = Array(d[8..<16]) }
            }
        }
        return (right + left, active == magic)
    }

    static func hex(_ s: String) -> [UInt8] { RadarDecoderConfig.bytes(fromHex: s) }
}

/// The phone's side of one connection, without any Bluetooth: feed it what FFF1 notifies, write what it
/// returns to FFF2.
struct SmartCoachSession {
    enum Event: Equatable {
        case write([UInt8])
        case authenticated(keyCheckPassed: Bool)
        case wrongPassword
        case speed(Int, SpeedUnit)
        case status(measuring: Bool?, battery: Int, usbPower: Bool)
        /// Every decrypted message, for the capture log.
        case decrypted([UInt8])
    }

    let password: [UInt8]
    private(set) var authenticated = false
    private(set) var unit: SpeedUnit = .mph
    private(set) var battery: Int?
    private var stage = 0
    private var cipher = [UInt8](repeating: 0, count: 24)
    private var key: [UInt8] = []
    /// The last speed message, to tell a new pitch from the same reading sent again.
    private var lastSpeedMessage: [UInt8]?

    init(password: [UInt8]) {
        self.password = password
    }

    /// The first write, once notifications on FFF1 are on.
    var start: [UInt8] { SmartCoach.passwordCommand(password) }

    /// Encrypted status request, sent every second once authenticated (it keeps the radar connected).
    var heartbeat: [UInt8]? { authenticated ? encrypt(SmartCoach.statusRequest) : nil }

    func encrypt(_ message: [UInt8]) -> [UInt8]? {
        SmartCoach.aes(message, key: key, decrypt: false)
    }

    mutating func handle(_ packet: [UInt8]) -> [Event] {
        guard packet.count >= 16 else { return [] }
        return authenticated ? handleEncrypted(Array(packet.prefix(16))) : handleKeyExchange(packet)
    }

    private mutating func handleKeyExchange(_ p: [UInt8]) -> [Event] {
        let type = p[2], sub = Int(p[3])
        if type == 12 { return [.wrongPassword] }
        guard type == 7, sub == stage, stage < 3 else { return [] }
        cipher.replaceSubrange(stage * 8..<stage * 8 + 8, with: p[6..<14])
        stage += 1
        switch stage {
        case 1: return [.write(SmartCoach.message(14, 5))]
        case 2: return [.write(SmartCoach.message(14, 6))]
        default:
            guard let derived = SmartCoach.sessionKey(fromCipher: cipher) else { return [] }
            key = derived.key
            authenticated = true
            var events: [Event] = [.authenticated(keyCheckPassed: derived.valid)]
            if let done = encrypt(SmartCoach.message(14, 7)) { events.append(.write(done)) }
            return events
        }
    }

    private mutating func handleEncrypted(_ p: [UInt8]) -> [Event] {
        guard let m = SmartCoach.aes(p, key: key, decrypt: true) else { return [] }
        var events: [Event] = [.decrypted(m)]
        switch (m[2], m[3]) {
        case (1, 0):
            let speed = Int(m[13])
            // The radar can repeat a reading: only a changed message (or one after a zero) is a new pitch.
            if speed > 0, m != lastSpeedMessage { events.append(.speed(speed, unit)) }
            lastSpeedMessage = speed > 0 ? m : nil
        case (3, 0):
            if m[12] <= 1 { unit = m[12] == 1 ? .kmh : .mph }
            battery = Int(m[10])
            let measuring: Bool? = m[13] == 1 ? true : m[13] == 2 ? false : nil
            events.append(.status(measuring: measuring, battery: Int(m[10]), usbPower: m[11] == 1))
        case (9, _):
            switch m[13] {
            case 3: unit = .mph
            case 4: unit = .kmh
            default: break
            }
        default:
            break
        }
        return events
    }
}
