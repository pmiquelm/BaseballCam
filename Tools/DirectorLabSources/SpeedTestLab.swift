import Foundation

/// `directorlab speedtest --live`: a video played at normal speed into the code the app uses while filming.
enum SpeedTestLab {
    static func live(_ url: URL, detector: PitchVersion, seconds: Double, told: PitchRegion?) async throws -> SpeedResult {
        let test = try LivePitches(detector: detector, clip: url.lastPathComponent), player = ClipPlayer(url: url, into: test)
        test.told = told
        var result = SpeedResult(kind: "filming", detector: detector)
        result.note = "On a Mac: no cameras."
        let began = SpeedMachine.now
        var sampler = ClipSpeedTest.Sampler(began: began)
        result.samples.append(sampler.sample())
        try await player.run(most: seconds)
        test.finish()
        test.fill(&result)
        result.video = player.state.video
        result.seconds = SpeedMachine.now - began
        result.framesSeen = nil
        result.samples.append(sampler.sample())
        result.finished = true
        return result
    }
}
