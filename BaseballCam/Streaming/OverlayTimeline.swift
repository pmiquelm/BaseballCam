import CoreImage
import Foundation

/// What's drawn over the video, on the host-clock timeline every frame uses: the live score from
/// PitchTracker and the pitch speeds from the radar. The delayed stream and the recordings ask
/// it what to draw for each frame's time, so a change lands at the same moment in both, and the
/// delayed stream shows it in step with the picture rather than when it happened to arrive.
///
/// Thread-safe: written from the main queue, read from the capture data queue.
final class OverlayTimeline {
    /// Which parts a destination shows (the stream and the recordings each have their own settings).
    struct Layers: Equatable {
        var live: Bool
        var speed: Bool
    }

    private struct LiveEntry { let t: Double; let id: Int; let state: ScoreBugState? }
    private struct SpeedEntry { let from: Double; var until: Double; let text: String }

    private let lock = NSLock()
    private var live: [LiveEntry] = []
    private var speeds: [SpeedEntry] = []
    private var nextId = 1
    /// Rendered graphics by frame height, live state and speed: only redrawn when something changes.
    private var cache: [String: CIImage] = [:]

    /// From host time `t` on, show `state` (nil takes the score down). A change never lands before
    /// the previous one.
    func setLive(_ state: ScoreBugState?, at t: Double) {
        lock.lock(); defer { lock.unlock() }
        let at = max(t, live.last?.t ?? -.infinity)
        live.append(LiveEntry(t: at, id: nextId, state: state))
        nextId += 1
        prune(before: at - 60)
    }

    /// Shows a pitch speed from host time `t` for `duration` seconds. A new pitch replaces the last one.
    func addSpeed(_ text: String, at t: Double, duration: Double) {
        lock.lock(); defer { lock.unlock() }
        speeds = speeds.map { var s = $0; s.until = min(s.until, t); return s }
        speeds.append(SpeedEntry(from: t, until: t + duration, text: text))
        prune(before: t - 60)
    }

    /// The pitch speed showing at host time `t` (as the stream shows it, before the delay), or nil.
    func speed(at t: Double) -> String? {
        lock.lock(); defer { lock.unlock() }
        return speeds.last(where: { t >= $0.from && t < $0.until })?.text
    }

    /// The graphic for a frame at host time `t` that is `height` pixels tall, or nil for none.
    func image(at t: Double, height: Int, layers: Layers) -> CIImage? {
        lock.lock(); defer { lock.unlock() }
        let entry = layers.live ? live.last(where: { $0.t <= t }) : nil
        let state = entry?.state
        let speed = layers.speed ? speeds.last(where: { t >= $0.from && t < $0.until })?.text : nil
        guard state != nil || speed != nil else { return nil }
        let key = "\(height)|\(state != nil ? entry?.id ?? 0 : 0)|\(speed ?? "")"
        if let hit = cache[key] { return hit }
        guard let image = ScoreBug.image(state: state, speed: speed, frameHeight: height) else { return nil }
        if cache.count > 24 { cache.removeAll() }
        cache[key] = image
        return image
    }

    /// Caller holds `lock`. The newest live entry at or before the cutoff is kept: it's still showing.
    private func prune(before cutoff: Double) {
        if let keep = live.lastIndex(where: { $0.t <= cutoff }), keep > 0 { live.removeFirst(keep) }
        speeds.removeAll { $0.until < cutoff }
    }
}
