import AVFoundation

enum QualityPreference: String, Codable, CaseIterable, Identifiable {
    case max        // highest resolution x frame rate the phone can sustain on both cameras
    case hd1080p60
    case hd1080p30

    var id: String { rawValue }
    var label: String {
        switch self {
        case .max: return "Max supported"
        case .hd1080p60: return "1080p60"
        case .hd1080p30: return "1080p30"
        }
    }
}

/// A single resolution/frame-rate configuration shared by the cameras in use.
/// Both cameras always use the same dimensions and fps so that the two files
/// line up frame-for-frame and the live stream encoder never sees a size change.
struct FormatChoice: CustomStringConvertible {
    let formats: [CameraRole: AVCaptureDevice.Format]
    let width: Int32
    let height: Int32
    let fps: Double

    var description: String { "\(width)x\(height) @ \(Int(fps))fps" }
}

struct FormatTier: Hashable, Codable {
    let width: Int32
    let height: Int32
    let fps: Double

    var score: Double { Double(width) * Double(height) * fps }

    /// e.g. "4K30", "1080p60"
    var shortLabel: String {
        let res: String
        switch height {
        case 2160: res = "4K"
        case 1440: res = "1440p"
        case 1080: res = "1080p"
        case 720: res = "720p"
        default: res = "\(height)p"
        }
        return "\(res)\(Int(fps.rounded()))"
    }
}

enum FormatSelector {
    /// Pixel formats we accept (8-bit 4:2:0 full or video range). We avoid 10-bit
    /// so Vision analysis and H.264 streaming stay simple.
    private static let acceptedSubtypes: Set<FourCharCode> = [
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    ]

    /// Ordered list of tiers to try, best first, for the given preference.
    static func tiers(for preference: QualityPreference, devices: [AVCaptureDevice]) -> [FormatTier] {
        switch preference {
        case .hd1080p60:
            return [FormatTier(width: 1920, height: 1080, fps: 60), FormatTier(width: 1920, height: 1080, fps: 30)]
        case .hd1080p30:
            return [FormatTier(width: 1920, height: 1080, fps: 30)]
        case .max:
            guard let first = devices.first else { return [] }
            let common = devices.dropFirst().reduce(Set(supportedTiers(of: first))) { $0.intersection(supportedTiers(of: $1)) }
            // 24 fps is only a thermal fallback, never a starting point for sports.
            return common.filter { $0.fps >= 30 }.sorted { $0.score > $1.score }
        }
    }

    /// Returns a multi-cam capable format on `device` matching `tier`, if any.
    static func format(on device: AVCaptureDevice, matching tier: FormatTier) -> AVCaptureDevice.Format? {
        let matches = device.formats.filter { f in
            guard f.isMultiCamSupported else { return false }
            guard acceptedSubtypes.contains(CMFormatDescriptionGetMediaSubType(f.formatDescription)) else { return false }
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            guard d.width == tier.width, d.height == tier.height else { return false }
            return f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= tier.fps - 0.01 }
        }
        // Prefer full-range, then binned formats (lower hardware cost), then lowest max fps
        // (formats that only reach the requested fps tend to be cheaper).
        return matches.sorted { a, b in
            let aFull = CMFormatDescriptionGetMediaSubType(a.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            let bFull = CMFormatDescriptionGetMediaSubType(b.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            if aFull != bFull { return aFull }
            if a.isVideoBinned != b.isVideoBinned { return a.isVideoBinned }
            return maxFPS(a) < maxFPS(b)
        }.first
    }

    /// 16:9 multi-cam resolutions the device supports, largest first.
    static func resolutions(of device: AVCaptureDevice) -> [(width: Int32, height: Int32)] {
        var seen = Set<Int64>()
        var out: [(width: Int32, height: Int32)] = []
        for t in supportedTiers(of: device).sorted(by: { $0.width > $1.width }) {
            let key = Int64(t.width) << 32 | Int64(t.height)
            if seen.insert(key).inserted { out.append((t.width, t.height)) }
        }
        return out
    }

    private static func supportedTiers(of device: AVCaptureDevice) -> [FormatTier] {
        var tiers: [FormatTier] = []
        for f in device.formats where f.isMultiCamSupported {
            guard acceptedSubtypes.contains(CMFormatDescriptionGetMediaSubType(f.formatDescription)) else { continue }
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            // 16:9 only, capped at 4K. Streaming/recording a baseball game in 4:3 is not useful.
            guard d.width * 9 == d.height * 16, d.width <= 3840 else { continue }
            for fps in [60.0, 30.0, 24.0] where maxFPS(f) >= fps - 0.01 {
                tiers.append(FormatTier(width: d.width, height: d.height, fps: fps))
            }
        }
        return tiers
    }

    private static func maxFPS(_ f: AVCaptureDevice.Format) -> Double {
        f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
    }
}
