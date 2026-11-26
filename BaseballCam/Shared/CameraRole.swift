import Foundation

/// The two "shots" the app records and switches between.
enum CameraRole: String, Codable, CaseIterable, Identifiable {
    case wide
    case tele

    var id: String { rawValue }
    var label: String { self == .wide ? "Wide" : "Zoom" }
    var other: CameraRole { self == .wide ? .tele : .wide }
}
