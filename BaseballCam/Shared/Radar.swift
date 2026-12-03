import Foundation

/// One speed reading from the radar. Written to radar.jsonl in a recording folder
/// (`t` = seconds on the shared video timeline) and read back by DirectorLab.
struct RadarReading: Codable {
    var t: Double
    var speed: Double
    var unit: SpeedUnit
    /// Raw packet, for re-decoding later if the decoder settings were wrong.
    var hex: String
    /// True when the speed graphic was drawn into the video files themselves, so exports
    /// (DirectorLab) don't draw it a second time.
    var burnedIn: Bool? = nil
    /// What the reading was taken for: a pitch (shown), or the ball off the bat / a throw
    /// ("followUp"), a speed no pitch has ("outOfRange"), or far faster than this pitcher ("outlier"),
    /// which are only logged. Nil in recordings from before this was decided.
    var role: PitchTiming.Role? = nil
    /// When the speed appeared (seconds on the timeline), a moment after the reading.
    var shownAt: Double? = nil
    /// Why it wasn't taken for a pitch.
    var note: String? = nil

    /// Drawn as a pitch speed (older recordings logged only pitches).
    var isPitch: Bool { role == nil || role == .pitch }
}

enum SpeedUnit: String, Codable, CaseIterable, Identifiable {
    case mph
    case kmh

    var id: String { rawValue }
    var label: String { self == .mph ? "mph" : "km/h" }
}

/// How the speed is encoded inside a Bluetooth packet. Found with the BLE explorer +
/// Tools/ble_decode.py, then entered in Settings. No code change needed.
enum RadarValueFormat: String, Codable, CaseIterable, Identifiable {
    case uint8
    case uint16LE
    case uint16BE
    case int16LE
    case uint32LE
    case float32LE
    /// Digits as ASCII text, e.g. "72.4".
    case ascii

    var id: String { rawValue }
}

struct RadarDecoderConfig: Codable, Equatable {
    var format: RadarValueFormat = .uint16LE
    /// Byte offset of the value inside the packet.
    var offset: Int = 0
    /// Multiply the raw value by this (e.g. 0.1 when the radar sends tenths).
    var scale: Double = 1
    /// Only decode packets that start with these bytes (hex, e.g. "a501"); empty = all packets.
    var requiredPrefixHex: String = ""
    var unit: SpeedUnit = .mph
    /// Readings outside this range are ignored (noise, zeros, status packets).
    var minSpeed: Double = 5
    var maxSpeed: Double = 120

    func decode(_ data: Data) -> Double? {
        let bytes = [UInt8](data)
        let prefix = Self.bytes(fromHex: requiredPrefixHex)
        if !prefix.isEmpty {
            guard bytes.count >= prefix.count, Array(bytes[0..<prefix.count]) == prefix else { return nil }
        }
        guard offset >= 0, offset < bytes.count else { return nil }

        func u(_ i: Int) -> UInt32 { UInt32(bytes[offset + i]) }
        func need(_ n: Int) -> Bool { offset + n <= bytes.count }

        let raw: Double?
        switch format {
        case .uint8:
            raw = Double(bytes[offset])
        case .uint16LE:
            raw = need(2) ? Double(u(0) | u(1) << 8) : nil
        case .uint16BE:
            raw = need(2) ? Double(u(0) << 8 | u(1)) : nil
        case .int16LE:
            raw = need(2) ? Double(Int16(bitPattern: UInt16(u(0) | u(1) << 8))) : nil
        case .uint32LE:
            raw = need(4) ? Double(u(0) | u(1) << 8 | u(2) << 16 | u(3) << 24) : nil
        case .float32LE:
            raw = need(4) ? Double(Float(bitPattern: u(0) | u(1) << 8 | u(2) << 16 | u(3) << 24)) : nil
        case .ascii:
            let text = String(decoding: bytes[offset...], as: UTF8.self)
            let number = text.drop { !$0.isNumber }.prefix { $0.isNumber || $0 == "." }
            raw = Double(number)
        }
        guard let raw, raw.isFinite else { return nil }
        let speed = raw * scale
        guard speed >= minSpeed, speed <= maxSpeed else { return nil }
        return speed
    }

    static func bytes(fromHex hex: String) -> [UInt8] {
        let clean = hex.lowercased().filter { $0.isHexDigit }
        var out: [UInt8] = []
        var i = clean.startIndex
        while i < clean.endIndex, let j = clean.index(i, offsetBy: 2, limitedBy: clean.endIndex) {
            if let b = UInt8(clean[i..<j], radix: 16) { out.append(b) }
            i = j
        }
        return out
    }
}

extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
