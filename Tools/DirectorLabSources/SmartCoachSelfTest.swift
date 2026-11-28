import Foundation

/// `DirectorLab smartcoach-selftest <vectors.json>`: checks the app's Smart Coach handshake
/// (BaseballCam/Shared/SmartCoach.swift) against vectors from Tools/ci/make_smartcoach_vectors.py.
enum SmartCoachSelfTest {
    private struct Vectors: Decodable {
        struct Derive: Decodable { var cipher: String; var key: String; var valid: Bool }
        struct Speed: Decodable { var speed: Int; var unit: SpeedUnit }
        struct Session: Decodable {
            var password: String
            var packets: [String]
            var expectedWrites: [String]
            var expectedHeartbeat: String
            var expectedSpeeds: [Speed]
            var expectedBattery: Int
        }
        struct Adv: Decodable { var hex: String; var password: String; var available: Bool }
        var derive: [Derive]
        var session: Session
        var advertisement: Adv
    }

    static func run(_ url: URL) throws {
        let v = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
        var failures: [String] = []
        func check(_ ok: Bool, _ what: String) {
            if !ok { failures.append(what) }
        }
        let hex = SmartCoach.hex

        for (i, d) in v.derive.enumerated() {
            let r = SmartCoach.sessionKey(fromCipher: hex(d.cipher))
            check(r?.key == hex(d.key), "derive \(i): key \(r.map { Data($0.key).hexString } ?? "nil") != \(d.key)")
            check(r?.valid == d.valid, "derive \(i): valid \(String(describing: r?.valid)) != \(d.valid)")
        }

        let adv = SmartCoach.advertisement(fromManufacturerData: Data(hex(v.advertisement.hex)))
        check(adv == SmartCoach.Advertisement(available: v.advertisement.available, password: hex(v.advertisement.password)),
              "advertisement parsed as \(String(describing: adv))")

        var session = SmartCoachSession(password: hex(v.session.password))
        var writes = [session.start]
        var speeds: [(Int, SpeedUnit)] = []
        var keyCheck = false
        for p in v.session.packets {
            for e in session.handle(hex(p)) {
                switch e {
                case .write(let w): writes.append(w)
                case .speed(let s, let u): speeds.append((s, u))
                case .authenticated(let ok): keyCheck = ok
                default: break
                }
            }
        }
        check(keyCheck, "session key check failed")
        check(writes.map { Data($0).hexString } == v.session.expectedWrites,
              "writes \(writes.map { Data($0).hexString }) != \(v.session.expectedWrites)")
        check(session.heartbeat.map { Data($0).hexString } == v.session.expectedHeartbeat, "heartbeat")
        check(speeds.map { $0.0 } == v.session.expectedSpeeds.map { $0.speed } && speeds.map { $0.1 } == v.session.expectedSpeeds.map { $0.unit },
              "speeds \(speeds) != \(v.session.expectedSpeeds.map { ($0.speed, $0.unit) })")
        check(session.battery == v.session.expectedBattery, "battery \(String(describing: session.battery))")

        var wrong = SmartCoachSession(password: [])
        check(wrong.handle(SmartCoach.message(12, 0)) == [.wrongPassword], "wrong password not reported")

        if failures.isEmpty {
            print("Smart Coach handshake OK (\(v.derive.count) key derivations, \(v.session.packets.count)-packet session)")
        } else {
            throw LabError("Smart Coach self-test failed:\n  " + failures.joined(separator: "\n  "))
        }
    }
}
