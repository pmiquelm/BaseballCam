import AVFoundation
import UIKit

/// Steps quality down when the phone gets hot, and back up once it has cooled down.
///
/// Order (each step waits to see whether it helped before taking the next):
///   1. "free" savings that don't touch the footage: half-rate Vision analysis, dimmer screen
///   2. frame rate: zoom camera first, then wide (60 → 30 → 24)
///   3. resolution: zoom camera first, then wide (e.g. 4K → 1080p → 720p)
/// Recovery undoes the steps in reverse order.
///
/// Heat signals: ProcessInfo.thermalState and the cameras' systemPressureState (whichever is worse).
final class ThermalGovernor {
    enum Step: Equatable {
        case reduceAnalysis
        case dimScreen
        case format(CameraRole, from: FormatTier, to: FormatTier)

        var description: String {
            switch self {
            case .reduceAnalysis: return "half-rate analysis"
            case .dimScreen: return "dimmed screen"
            case .format(let role, let from, let to):
                return "\(role.label) \(from.shortLabel) → \(to.shortLabel)"
            }
        }
    }

    struct Settings: Codable, Equatable {
        var enabled = true
        var minFPS: Double = 24
        var minHeight: Int32 = 720
        /// Seconds to wait after a step before taking another (shorter when critical).
        var stepInterval: Double = 45
        var criticalStepInterval: Double = 10
        /// Undo one step after this long at "nominal"...
        var recoverAfterNominal: Double = 180
        /// ...or this long at "fair".
        var recoverAfterFair: Double = 600
    }

    /// 0 nominal, 1 fair, 2 serious, 3 critical
    private(set) var level = 0
    private(set) var applied: [Step] = []
    var settings = Settings()

    private let camera: MultiCamController
    /// Called on main for UI + recording log.
    var onChange: ((String, [Step]) -> Void)?
    /// Called to apply/undo the analysis-rate step.
    var setReducedAnalysis: ((Bool) -> Void)?

    private var pressureLevel = 0
    private var lastStepAt: Date = .distantPast
    private var coolSince: Date?
    private var busy = false
    private var savedBrightness: CGFloat?
    private var timer: Timer?

    init(camera: MultiCamController) {
        self.camera = camera
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.evaluate() }
    }

    func updatePressure(_ level: AVCaptureDevice.SystemPressureState.Level) {
        switch level {
        case .nominal: pressureLevel = 0
        case .fair: pressureLevel = 1
        case .serious: pressureLevel = 2
        default: pressureLevel = 3 // critical / shutdown
        }
        evaluate()
    }

    /// Undo everything (e.g. the camera was reconfigured from scratch).
    func reset() {
        applied = []
        restoreBrightness()
        setReducedAnalysis?(false)
    }

    // MARK: - Policy

    private func evaluate() {
        let thermal: Int
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = 0
        case .fair: thermal = 1
        case .serious: thermal = 2
        default: thermal = 3
        }
        level = max(thermal, pressureLevel)
        guard settings.enabled, !busy else { return }

        let now = Date()
        if level >= 2 {
            coolSince = nil
            let interval = level >= 3 ? settings.criticalStepInterval : settings.stepInterval
            guard now.timeIntervalSince(lastStepAt) >= interval else { return }
            if let step = nextStep() {
                apply(step)
            } else if level >= 3 {
                onChange?("Phone is critically hot and quality is at minimum: shade it or stop soon.", applied)
                lastStepAt = now
            }
        } else if !applied.isEmpty {
            if coolSince == nil { coolSince = now }
            let needed = level == 0 ? settings.recoverAfterNominal : settings.recoverAfterFair
            if let since = coolSince, now.timeIntervalSince(since) >= needed {
                undoLastStep()
                coolSince = now // wait again before the next recovery step
            }
        }
    }

    private func nextStep() -> Step? {
        if !applied.contains(.reduceAnalysis) { return .reduceAnalysis }
        if !applied.contains(.dimScreen) { return .dimScreen }

        let tiers = camera.currentTiers
        // The cameras in use (one in a single-camera setup), zoom camera first on ties.
        let active: [(CameraRole, FormatTier)] = [CameraRole.tele, .wide].compactMap { role in tiers[role].map { (role, $0) } }
        guard !active.isEmpty else { return nil }

        // Frame rate first: the camera with the higher fps, zoom camera on ties.
        let fpsOrder = active.enumerated().sorted { a, b in
            a.element.1.fps != b.element.1.fps ? a.element.1.fps > b.element.1.fps : a.offset < b.offset
        }.map { $0.element }
        for (role, tier) in fpsOrder {
            if let lower = lowerFPS(tier.fps), lower >= settings.minFPS {
                let candidate = FormatTier(width: tier.width, height: tier.height, fps: lower)
                if supports(role, candidate) { return .format(role, from: tier, to: candidate) }
            }
        }

        // Then resolution: the camera with more pixels, zoom camera on ties.
        let resOrder = active.enumerated().sorted { a, b in
            a.element.1.height != b.element.1.height ? a.element.1.height > b.element.1.height : a.offset < b.offset
        }.map { $0.element }
        for (role, tier) in resOrder {
            let lower = camera.resolutions(for: role)
                .filter { $0.height < tier.height && $0.height >= settings.minHeight }
                .first // largest of the smaller ones
            if let lower {
                let candidate = FormatTier(width: lower.width, height: lower.height, fps: tier.fps)
                if supports(role, candidate) { return .format(role, from: tier, to: candidate) }
            }
        }
        return nil
    }

    private func lowerFPS(_ fps: Double) -> Double? {
        [60.0, 30.0, 24.0].first { $0 < fps - 0.5 }
    }

    private func supports(_ role: CameraRole, _ tier: FormatTier) -> Bool {
        guard let device = camera.configuration?.pair.device(for: role) else { return false }
        return FormatSelector.format(on: device, matching: tier) != nil
    }

    // MARK: - Applying

    private func apply(_ step: Step) {
        lastStepAt = Date()
        switch step {
        case .reduceAnalysis:
            setReducedAnalysis?(true)
            finish(step, undo: false)
        case .dimScreen:
            savedBrightness = UIScreen.main.brightness
            UIScreen.main.brightness = min(UIScreen.main.brightness, 0.3)
            finish(step, undo: false)
        case .format(let role, _, let to):
            busy = true
            camera.setFormat(to, for: role) { [weak self] ok in
                self?.busy = false
                if ok { self?.finish(step, undo: false) }
            }
        }
    }

    private func undoLastStep() {
        guard let step = applied.last else { return }
        switch step {
        case .reduceAnalysis:
            setReducedAnalysis?(false)
            finish(step, undo: true)
        case .dimScreen:
            restoreBrightness()
            finish(step, undo: true)
        case .format(let role, let from, _):
            busy = true
            camera.setFormat(from, for: role) { [weak self] ok in
                self?.busy = false
                if ok { self?.finish(step, undo: true) }
            }
        }
    }

    private func finish(_ step: Step, undo: Bool) {
        if undo {
            if let i = applied.lastIndex(of: step) { applied.remove(at: i) }
            onChange?("Cooled down: restored \(step.description)", applied)
        } else {
            applied.append(step)
            onChange?("Phone is hot: \(step.description)", applied)
        }
    }

    private func restoreBrightness() {
        if let b = savedBrightness { UIScreen.main.brightness = b }
        savedBrightness = nil
    }
}
