import Foundation

/// `directorlab speedtest --live`: a video played at normal speed into the code the app uses while filming.
enum SpeedTestLab {
    static func live(_ url: URL, load: PitchLoad, seconds: Double) async throws -> SpeedResult {
        let test = LiveLoad(load: load, playsClip: true), player = ClipPlayer(url: url, into: test)
        var result = SpeedResult(kind: "filming", load: load)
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
