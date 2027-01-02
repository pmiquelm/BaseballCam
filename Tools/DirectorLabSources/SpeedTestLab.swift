import Foundation

/// `directorlab speedtest --live`: a video played at normal speed into the code the app uses while filming.
enum SpeedTestLab {
    static func live(_ url: URL, detector: PitchVersion, seconds: Double, told: PitchRegion?, onField: Bool = false) async throws -> SpeedResult {
        let test = try LivePitches(detector: detector, clip: url.lastPathComponent, onField: onField), player = ClipPlayer(url: url, into: test)
        test.told = told
        var result = SpeedResult(kind: "filming", detector: detector)
        result.note = "On a Mac: no cameras."
        let began = SpeedMachine.now
        let samples = Samples(test, began: began)
        defer { samples.stop() }
        try await player.run(most: seconds)
        samples.stop()
        test.finish()
        test.fill(&result)
        result.video = player.state.video
        result.seconds = SpeedMachine.now - began
        result.framesSeen = nil
        samples.take()
        result.samples = samples.all
        result.finished = true
        return result
    }

    /// One every 5 seconds, as in the app.
    private final class Samples {
        private(set) var all: [SpeedResult.Sample] = []
        private let test: LivePitches, queue = DispatchQueue(label: "samples"), timer: DispatchSourceTimer
        private var sampler: ClipSpeedTest.Sampler, work = (due: 0, done: 0)

        init(_ test: LivePitches, began: Double) {
            self.test = test
            sampler = ClipSpeedTest.Sampler(began: began)
            timer = DispatchSource.makeTimerSource(queue: queue)
            all.append(sampler.sample())
            timer.schedule(deadline: .now() + 5, repeating: 5)
            timer.setEventHandler { [weak self] in self?.take() }
            timer.resume()
        }

        /// Once it's back, no more are taken on their own.
        func stop() { timer.cancel(); queue.sync {} }

        func take() {
            var s = sampler.sample()
            let now = test.progress
            if now.due > work.due { s.inTime = Double(now.done - work.done) / Double(now.due - work.due) }
            work = (now.due, now.done)
            s.took = sampler.took(test.taken)
            all.append(s)
        }
    }
}
