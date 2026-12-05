import CoreGraphics
import Foundation
import ImageIO

/// `DirectorLab scorebug-sample <folder>`: draws the app's live score graphic (BaseballCam/Shared/ScoreBug.swift)
/// for a few made-up situations, at 1080p and 720p, as PNGs. CI runs it so a change to the graphic can be
/// looked at without a phone, and checks it decodes the JSON PitchTracker sends.
enum ScoreBugSample {
    static func run(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // As PitchTracker's buildLiveState (js/game.js) sends it.
        let json = """
        {"v":1,"gameKey":"k","gameId":"2026-11-30-LIVE","changedAt":1764500000000,"sentAt":1764500000100,
         "away":{"name":"Tigers","short":"TIG","runs":3},"home":{"name":"Bonn Capitals","short":"BC","runs":10},
         "inning":7,"half":"bottom","outs":2,"balls":3,"strikes":2,"bases":[true,false,true],"inPlay":false,
         "pitcher":{"name":"Garcia","pitches":87},"batter":{"name":"Lopez","number":"12","line":"1-2, K, 1B"},
         "somethingNew":true}
        """
        let full = try JSONDecoder().decode(ScoreBugState.self, from: Data(json.utf8))
        guard full.away?.short == "TIG", full.home?.runs == 10, full.bases == [true, false, true],
              full.batter?.line == "1-2, K, 1B", full.pitcher?.pitches == 87 else {
            throw LabError("ScoreBugState didn't decode PitchTracker's JSON: \(full)")
        }
        var first = full
        first.inning = 1; first.half = "top"; first.outs = 0; first.balls = 0; first.strikes = 0
        first.bases = [false, false, false]; first.away?.runs = 0; first.home?.runs = 0
        first.batter = .init(name: "Christopher Montgomery-Smith", number: "", line: "")
        first.pitcher = .init(name: "", pitches: 0)
        let minimal = try JSONDecoder().decode(ScoreBugState.self, from: Data(#"{"v":1}"#.utf8))
        var long = full
        long.away = .init(name: "Bonn Capitals", short: "CAP", runs: 12)
        long.home = .init(name: "Mainz Athletics", short: "ATH", runs: 9)
        long.inning = 11
        long.pitcher = .init(name: "Maximilian Alexander von Hohenberg-Schwarzenau", pitches: 104)
        long.batter = .init(name: "Christopher Montgomery-Smith", number: "99", line: "2-5, K, 1B, GO, BB, HR, FO")

        // As PitchTracker sends a Live BP session (buildBpLiveState in js/game.js).
        let bpJSON = """
        {"v":1,"mode":"bp","gameKey":"b","gameId":"2026-12-05-BP","changedAt":1764900000000,
         "team":{"name":"Berlin Skylarks","short":"SKY"},"balls":1,"strikes":2,"inPlay":false,
         "pitcher":{"name":"Müller","pitches":34},"batter":{"name":"Schmidt","number":"12","line":"1-2, K, 1B"}}
        """
        let bp = try JSONDecoder().decode(ScoreBugState.self, from: Data(bpJSON.utf8))
        guard bp.isBp, bp.team?.short == "SKY", bp.away == nil, bp.batter?.line == "1-2, K, 1B", bp.pitcher?.pitches == 34 else {
            throw LabError("ScoreBugState didn't decode PitchTracker's Live BP JSON: \(bp)")
        }
        var bpLong = bp
        bpLong.pitcher = long.pitcher
        bpLong.batter = long.batter

        let samples: [(String, ScoreBugState?, String?)] = [
            ("bp", bp, nil),
            ("bp-speed", bp, "72 mph"),
            ("bp-long-names", bpLong, "102 km/h"),
            ("full", full, nil),
            ("full-speed", full, "72 mph"),
            ("first-pitch", first, nil),
            ("minimal", minimal, nil),
            ("speed-only", nil, "68 mph"),
            ("long-names", long, nil),
            ("long-names-speed", long, "102 km/h"),
        ]
        for height in [1080, 720] {
            for (name, state, speed) in samples {
                guard let image = ScoreBug.cgImage(state: state, speed: speed, frameHeight: height) else {
                    throw LabError("No graphic for \(name)")
                }
                guard image.width % 2 == 0, image.height % 2 == 0, image.width < height * 16 / 9 / 2 else {
                    throw LabError("\(name) at \(height)p is \(image.width)×\(image.height)")
                }
                let url = folder.appendingPathComponent("scorebug-\(name)-\(height)p.png")
                guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
                    throw LabError("Can't write \(url.path)")
                }
                CGImageDestinationAddImage(dest, image, nil)
                guard CGImageDestinationFinalize(dest) else { throw LabError("Can't write \(url.path)") }
                print("\(url.lastPathComponent): \(image.width)×\(image.height)")
            }
        }
        if ScoreBug.cgImage(state: nil, speed: nil, frameHeight: 1080) != nil { throw LabError("Graphic with nothing to show") }
    }
}
