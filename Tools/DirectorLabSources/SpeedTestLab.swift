import CoreImage
import Foundation

/// `directorlab speedtest --live`: a video played at normal speed into the code the app uses while filming.
enum SpeedTestLab {
    static func live(_ url: URL, load: PitchLoad, seconds: Double) async throws -> SpeedResult {
        let source = try await FrameSource.open(url, length: seconds, maxWidth: 3840)
        let renderer = AnalysisRenderer(), test = LiveLoad(load: load)
        var result = SpeedResult(kind: "filming", load: load)
        result.note = "A video played at normal speed on a Mac: no cameras."
        let began = SpeedMachine.now
        var sampler = ClipSpeedTest.Sampler(began: began), lastSample = began
        result.samples.append(sampler.sample())
        while try await step(source, renderer, test, began: began) {
            if SpeedMachine.now - lastSample >= 5 { lastSample = SpeedMachine.now; result.samples.append(sampler.sample()) }
        }
        test.finish()
        test.fill(&result)
        result.seconds = SpeedMachine.now - began
        result.samples.append(sampler.sample())
        result.finished = true
        return result
    }

    private static func step(_ source: FrameSource, _ renderer: AnalysisRenderer, _ test: LiveLoad, began: Double) async throws -> Bool {
        guard let frame = source.next() else { return false }
        let wait = began + frame.t - SpeedMachine.now
        if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
        autoreleasepool { if let buffer = renderer.pixelBuffer(from: frame.image) { test.submit(buffer, time: frame.t) } }
        return true
    }
}
