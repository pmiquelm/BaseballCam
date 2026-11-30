import AVFoundation

/// Which physical lens to use for the "wide" shot.
enum WideLensPreference: String, Codable, CaseIterable, Identifiable {
    case wide       // 1x main camera
    case ultraWide  // 0.5x

    var id: String { rawValue }
    var label: String { self == .wide ? "1x Main" : "0.5x Ultra Wide" }
}

/// Record both cameras (auto director), or just one.
enum CameraSetup: String, Codable, CaseIterable, Identifiable {
    case dual
    case wideOnly
    case zoomOnly

    var id: String { rawValue }
    var label: String {
        switch self {
        case .dual: return "Both (auto switching)"
        case .wideOnly: return "Wide only"
        case .zoomOnly: return "Zoom only"
        }
    }
    var roles: [CameraRole] {
        switch self {
        case .dual: return [.wide, .tele]
        case .wideOnly: return [.wide]
        case .zoomOnly: return [.tele]
        }
    }
    /// The only camera, in a single-camera setup.
    var single: CameraRole? { roles.count == 1 ? roles[0] : nil }
}

struct CameraPair {
    let wide: AVCaptureDevice
    let tele: AVCaptureDevice

    func device(for role: CameraRole) -> AVCaptureDevice { role == .wide ? wide : tele }

    /// Approximate optical magnification of the tele lens relative to the wide lens,
    /// computed from the horizontal fields of view of the active formats.
    var opticalZoomRatio: Double {
        let fw = Double(wide.activeFormat.videoFieldOfView) * .pi / 180
        let ft = Double(tele.activeFormat.videoFieldOfView) * .pi / 180
        guard ft > 0 else { return 1 }
        return tan(fw / 2) / tan(ft / 2)
    }
}

enum CameraDiscovery {
    static var isMultiCamSupported: Bool { AVCaptureMultiCamSession.isMultiCamSupported }

    /// Finds a pair of back cameras that can run simultaneously.
    ///
    /// Preference order:
    /// 1. `preferred` wide lens + telephoto (e.g. 1x + 4x on iPhone 17 Pro)
    /// 2. the other wide lens + telephoto
    /// 3. ultra wide + 1x main (phones without a telephoto; "zoom" is the 1x lens,
    ///    optionally with digital zoom)
    static func findPair(preferred: WideLensPreference) -> CameraPair? {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera],
            mediaType: .video,
            position: .back
        )
        let devices = discovery.devices
        let sets = discovery.supportedMultiCamDeviceSets

        func device(_ type: AVCaptureDevice.DeviceType) -> AVCaptureDevice? {
            devices.first { $0.deviceType == type }
        }
        func canRunTogether(_ a: AVCaptureDevice, _ b: AVCaptureDevice) -> Bool {
            sets.contains { $0.contains(a) && $0.contains(b) }
        }

        let main = device(.builtInWideAngleCamera)
        let ultra = device(.builtInUltraWideCamera)
        let tele = device(.builtInTelephotoCamera)

        let preferredWide = preferred == .wide ? main : ultra
        let otherWide = preferred == .wide ? ultra : main

        var candidates: [(AVCaptureDevice?, AVCaptureDevice?)] = [
            (preferredWide, tele),
            (otherWide, tele),
            (ultra, main),
        ]
        candidates = candidates.filter { $0.0 != nil && $0.1 != nil }

        for (w, t) in candidates {
            if let w, let t, canRunTogether(w, t) {
                return CameraPair(wide: w, tele: t)
            }
        }
        return nil
    }
}
