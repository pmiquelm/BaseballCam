import AVFoundation
import UIKit

protocol MultiCamControllerDelegate: AnyObject {
    /// Called on `MultiCamController.dataQueue`.
    func multiCam(_ controller: MultiCamController, didOutputVideo sampleBuffer: CMSampleBuffer, role: CameraRole)
    /// Called on `MultiCamController.dataQueue`.
    func multiCam(_ controller: MultiCamController, didOutputAudio sampleBuffer: CMSampleBuffer)
}

struct CaptureConfiguration {
    let pair: CameraPair
    /// The cameras actually running: both, or one in a single-camera setup.
    let roles: [CameraRole]
    var single: CameraRole? { roles.count == 1 ? roles[0] : nil }
    let format: FormatChoice
    let hardwareCost: Float
    let systemPressureCost: Float
    let opticalZoomRatio: Double
    let videoRecordingSettings: [CameraRole: [String: Any]]
    let audioRecordingSettings: [String: Any]?
}

enum CaptureError: LocalizedError {
    case multiCamNotSupported
    case noCameraPair
    case noFormatFits
    case cannotAddInput(String)
    case cannotAddOutput(String)
    case cannotConnect(String)

    var errorDescription: String? {
        switch self {
        case .multiCamNotSupported: return "This iPhone does not support recording from two cameras at once."
        case .noCameraPair: return "Could not find two back cameras that can run at the same time."
        case .noFormatFits: return "No video format fits within the multi-camera hardware budget."
        case .cannotAddInput(let s): return "Cannot add camera input: \(s)"
        case .cannotAddOutput(let s): return "Cannot add output: \(s)"
        case .cannotConnect(let s): return "Cannot connect: \(s)"
        }
    }
}

/// Owns the `AVCaptureMultiCamSession` with the wide camera, the tele camera and the microphone.
///
/// Everything is wired with manual connections (required for multi-cam): one
/// video data output + one preview layer per camera, plus one audio data output.
final class MultiCamController: NSObject {
    let session = AVCaptureMultiCamSession()
    let sessionQueue = DispatchQueue(label: "baseballcam.session")
    /// All sample buffers (both cameras + audio) are delivered on this one serial queue,
    /// so recording code never needs to synchronise between cameras.
    let dataQueue = DispatchQueue(label: "baseballcam.data", qos: .userInitiated)

    weak var delegate: MultiCamControllerDelegate?

    let widePreviewLayer: AVCaptureVideoPreviewLayer
    let telePreviewLayer: AVCaptureVideoPreviewLayer

    private(set) var configuration: CaptureConfiguration?

    /// Current format of each camera. Starts equal for both; the thermal governor can lower
    /// one camera at a time. Readable from any thread.
    var currentTiers: [CameraRole: FormatTier] { tiers.get() }
    private let tiers = Locked<[CameraRole: FormatTier]>([:])
    /// Digital zoom per camera (re-applied after a format change). Session queue only.
    private var zoomFactors: [CameraRole: CGFloat] = [:]

    private let wideOutput = AVCaptureVideoDataOutput()
    private let teleOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()

    private var pressureObservations: [NSKeyValueObservation] = []
    var onSystemPressureChange: ((AVCaptureDevice.SystemPressureState.Level) -> Void)?
    var onRuntimeError: ((Error) -> Void)?

    /// Rotation for landscape with the USB-C port on the right (the app is locked to this).
    private let rotationAngle: CGFloat = 0

    override init() {
        widePreviewLayer = AVCaptureVideoPreviewLayer(sessionWithNoConnection: session)
        telePreviewLayer = AVCaptureVideoPreviewLayer(sessionWithNoConnection: session)
        widePreviewLayer.videoGravity = .resizeAspect
        telePreviewLayer.videoGravity = .resizeAspect
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(runtimeError(_:)),
                                               name: AVCaptureSession.runtimeErrorNotification, object: session)
    }

    // MARK: - Permissions

    static func requestPermissions() async -> Bool {
        let video = await AVCaptureDevice.requestAccess(for: .video)
        let audio = await AVCaptureDevice.requestAccess(for: .audio)
        return video && audio
    }

    // MARK: - Configuration

    /// Builds the session. Call from `sessionQueue`.
    func configure(wideLens: WideLensPreference, quality: QualityPreference, setup: CameraSetup) throws -> CaptureConfiguration {
        guard CameraDiscovery.isMultiCamSupported else { throw CaptureError.multiCamNotSupported }
        guard let pair = CameraDiscovery.findPair(preferred: wideLens) else { throw CaptureError.noCameraPair }

        if session.isRunning { session.stopRunning() }

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        // Tear down any previous configuration.
        session.connections.forEach { session.removeConnection($0) }
        session.outputs.forEach { session.removeOutput($0) }
        session.inputs.forEach { session.removeInput($0) }

        // Video inputs + outputs + previews (only the cameras in use: one camera leaves more of the
        // hardware budget, and heat, for that one).
        let roles = setup.roles
        if roles.contains(.wide) { try addCamera(pair.wide, output: wideOutput, preview: widePreviewLayer, name: "wide") }
        if roles.contains(.tele) { try addCamera(pair.tele, output: teleOutput, preview: telePreviewLayer, name: "tele") }

        // Audio.
        try addMicrophone()

        // Pick the best format that both cameras can run together.
        let format = try selectFormat(pair: pair, roles: roles, quality: quality)

        var videoSettings: [CameraRole: [String: Any]] = [:]
        for role in roles {
            let output = role == .wide ? wideOutput : teleOutput
            videoSettings[role] = output.recommendedVideoSettings(forVideoCodecType: .hevc, assetWriterOutputFileType: .mov) ?? [:]
        }
        let audioSettings = audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov) as? [String: Any]

        observePressure(roles.map(pair.device(for:)))

        let config = CaptureConfiguration(
            pair: pair,
            roles: roles,
            format: format,
            hardwareCost: session.hardwareCost,
            systemPressureCost: session.systemPressureCost,
            opticalZoomRatio: pair.opticalZoomRatio,
            videoRecordingSettings: videoSettings,
            audioRecordingSettings: audioSettings
        )
        configuration = config
        return config
    }

    func start() {
        sessionQueue.async { if !self.session.isRunning { self.session.startRunning() } }
    }

    func stop() {
        sessionQueue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    /// Extra digital zoom on top of the lens (1.0 = native lens).
    func setZoom(_ factor: CGFloat, for role: CameraRole) {
        guard let config = configuration, config.roles.contains(role) else { return }
        let device = config.pair.device(for: role)
        sessionQueue.async {
            self.zoomFactors[role] = factor
            do {
                try device.lockForConfiguration()
                let maxZoom = min(device.activeFormat.videoMaxZoomFactor, 10)
                device.videoZoomFactor = max(device.minAvailableVideoZoomFactor, min(factor, maxZoom))
                device.unlockForConfiguration()
            } catch {
                print("zoom failed: \(error)")
            }
        }
    }

    /// Supported 16:9 resolutions for a camera, largest first.
    func resolutions(for role: CameraRole) -> [(width: Int32, height: Int32)] {
        guard let device = configuration?.pair.device(for: role) else { return [] }
        return FormatSelector.resolutions(of: device)
    }

    /// Changes one camera's resolution / frame rate while running (and recording: the file
    /// writers scale frames to the file's original size, so files stay continuous).
    func setFormat(_ tier: FormatTier, for role: CameraRole, completion: @escaping (Bool) -> Void) {
        guard let device = configuration?.pair.device(for: role) else { completion(false); return }
        sessionQueue.async {
            guard let format = FormatSelector.format(on: device, matching: tier) else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            self.session.beginConfiguration()
            var ok = true
            do { try self.apply(format, fps: tier.fps, to: device) } catch { ok = false }
            self.session.commitConfiguration()
            if ok {
                self.tiers.mutate { $0[role] = tier }
                // A new active format resets digital zoom.
                if let zoom = self.zoomFactors[role], zoom != 1 { self.setZoom(zoom, for: role) }
            }
            DispatchQueue.main.async { completion(ok) }
        }
    }

    // MARK: - Private

    @discardableResult
    private func addCamera(_ device: AVCaptureDevice, output: AVCaptureVideoDataOutput,
                           preview: AVCaptureVideoPreviewLayer, name: String) throws -> AVCaptureInput.Port {
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw CaptureError.cannotAddInput(name) }
        session.addInputWithNoConnections(input)

        guard let port = input.ports(for: .video, sourceDeviceType: device.deviceType, sourceDevicePosition: .back).first else {
            throw CaptureError.cannotConnect("\(name) has no video port")
        }

        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        // We'd rather drop a late frame than build an ever-growing backlog with two cameras.
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: dataQueue)
        guard session.canAddOutput(output) else { throw CaptureError.cannotAddOutput(name) }
        session.addOutputWithNoConnections(output)

        let connection = AVCaptureConnection(inputPorts: [port], output: output)
        guard session.canAddConnection(connection) else { throw CaptureError.cannotConnect("\(name) output") }
        session.addConnection(connection)
        if connection.isVideoRotationAngleSupported(rotationAngle) { connection.videoRotationAngle = rotationAngle }
        // Phone is on a tripod: stabilisation only adds latency and crops the frame.
        if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .off }

        let previewConnection = AVCaptureConnection(inputPort: port, videoPreviewLayer: preview)
        guard session.canAddConnection(previewConnection) else { throw CaptureError.cannotConnect("\(name) preview") }
        session.addConnection(previewConnection)
        if previewConnection.isVideoRotationAngleSupported(rotationAngle) { previewConnection.videoRotationAngle = rotationAngle }

        return port
    }

    private func addMicrophone() throws {
        guard let mic = AVCaptureDevice.default(for: .audio) else { return }
        let input = try AVCaptureDeviceInput(device: mic)
        guard session.canAddInput(input) else { throw CaptureError.cannotAddInput("microphone") }
        session.addInputWithNoConnections(input)

        // Prefer the back-facing mic beam (pointing at the field); fall back to omni.
        let port = input.ports(for: .audio, sourceDeviceType: mic.deviceType, sourceDevicePosition: .back).first
            ?? input.ports(for: .audio, sourceDeviceType: mic.deviceType, sourceDevicePosition: .unspecified).first
        guard let port else { throw CaptureError.cannotConnect("microphone has no port") }

        audioOutput.setSampleBufferDelegate(self, queue: dataQueue)
        guard session.canAddOutput(audioOutput) else { throw CaptureError.cannotAddOutput("audio") }
        session.addOutputWithNoConnections(audioOutput)

        let connection = AVCaptureConnection(inputPorts: [port], output: audioOutput)
        guard session.canAddConnection(connection) else { throw CaptureError.cannotConnect("audio") }
        session.addConnection(connection)
    }

    /// Tries each tier from best to worst and keeps the first one whose
    /// `hardwareCost` stays within budget (<= 1.0).
    private func selectFormat(pair: CameraPair, roles: [CameraRole], quality: QualityPreference) throws -> FormatChoice {
        let tiers = FormatSelector.tiers(for: quality, devices: roles.map(pair.device(for:)))
        tierLoop: for tier in tiers {
            var formats: [CameraRole: AVCaptureDevice.Format] = [:]
            for role in roles {
                let device = pair.device(for: role)
                guard let f = FormatSelector.format(on: device, matching: tier) else { continue tierLoop }
                do { try apply(f, fps: tier.fps, to: device) } catch { continue tierLoop }
                formats[role] = f
            }
            if session.hardwareCost <= 1.0 {
                print("Selected format \(tier.width)x\(tier.height)@\(tier.fps) hardwareCost=\(session.hardwareCost) pressureCost=\(session.systemPressureCost)")
                self.tiers.set(Dictionary(uniqueKeysWithValues: roles.map { ($0, tier) }))
                return FormatChoice(formats: formats, width: tier.width, height: tier.height, fps: tier.fps)
            }
        }
        throw CaptureError.noFormatFits
    }

    private func apply(_ format: AVCaptureDevice.Format, fps: Double, to device: AVCaptureDevice) throws {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        device.activeFormat = format
        let duration = CMTime(value: 1, timescale: CMTimeScale(fps.rounded()))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
    }

    private func observePressure(_ devices: [AVCaptureDevice]) {
        pressureObservations = devices.map { device in
            device.observe(\.systemPressureState, options: [.new]) { [weak self] device, _ in
                self?.onSystemPressureChange?(device.systemPressureState.level)
            }
        }
    }

    @objc private func runtimeError(_ note: Notification) {
        guard let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error else { return }
        onRuntimeError?(error)
        // Media services reset: try to restart.
        if (error as? AVError)?.code == .mediaServicesWereReset {
            start()
        }
    }
}

extension MultiCamController: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === wideOutput {
            delegate?.multiCam(self, didOutputVideo: sampleBuffer, role: .wide)
        } else if output === teleOutput {
            delegate?.multiCam(self, didOutputVideo: sampleBuffer, role: .tele)
        } else if output === audioOutput {
            delegate?.multiCam(self, didOutputAudio: sampleBuffer)
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let reason = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason, attachmentModeOut: nil) as? String
        let names: [(CFString, String)] = [(kCMSampleBufferDroppedFrameReason_FrameWasLate, "the app was busy"),
                                           (kCMSampleBufferDroppedFrameReason_OutOfBuffers, "no free picture memory"),
                                           (kCMSampleBufferDroppedFrameReason_Discontinuity, "the camera skipped")]
        let why = names.first { ($0.0 as String) == reason }?.1 ?? "unknown"
        DropCounter.shared.increment(output === wideOutput ? .wide : .tele, why: why)
    }
}

/// Thread-safe counter of frames the capture pipeline dropped (shown in the HUD).
final class DropCounter {
    static let shared = DropCounter()
    private let lock = NSLock()
    private var counts: [CameraRole: Int] = [:], whys: [String: Int] = [:]

    func increment(_ role: CameraRole, why: String) {
        lock.lock(); counts[role, default: 0] += 1; whys[why, default: 0] += 1; lock.unlock()
    }

    /// How many for each reason iOS gave.
    var reasons: [String: Int] { lock.lock(); defer { lock.unlock() }; return whys }

    func snapshot() -> [CameraRole: Int] {
        lock.lock(); defer { lock.unlock() }
        return counts
    }

    func reset() {
        lock.lock(); counts = [:]; whys = [:]; lock.unlock()
    }
}
