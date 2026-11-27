import Foundation

/// Where recordings go: the iPhone's own storage, or a folder on an external USB-C drive.
///
/// The drive folder is picked once with the Files picker. iOS hands back a security-scoped URL;
/// we keep a bookmark to it so the app can write there again after relaunches, as long as
/// the same drive is plugged in.
final class StorageLocation: ObservableObject {
    /// The picked folder on the drive, if it resolves (it may still be unplugged: see `isDriveAvailable`).
    @Published private(set) var driveFolder: URL?
    @Published private(set) var driveFolderName: String?

    private static let bookmarkKey = "BaseballCam.externalFolderBookmark"
    private var accessing: URL?

    /// Recordings inside the picked folder live in this subfolder.
    static let driveSubfolder = "BaseballCam Recordings"

    static var internalRoot: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Recordings", isDirectory: true)
    }

    init() {
        resolveBookmark()
    }

    // MARK: - Picking

    /// Called with the URL from the folder picker.
    func setDriveFolder(_ url: URL) throws {
        let started = url.startAccessingSecurityScopedResource()
        defer { if started && accessing != url { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(bookmark, forKey: Self.bookmarkKey)
        resolveBookmark()
    }

    func clearDriveFolder() {
        UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        stopAccessing()
        driveFolder = nil
        driveFolderName = nil
    }

    // MARK: - State

    /// True when the drive is plugged in and its folder is writable.
    var isDriveAvailable: Bool {
        guard let root = driveRecordingsRoot else { return false }
        if !FileManager.default.fileExists(atPath: root.path) {
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        return FileManager.default.isWritableFile(atPath: root.path)
    }

    var driveRecordingsRoot: URL? {
        // Re-resolve if the drive was plugged in after launch.
        if driveFolder == nil { resolveBookmark() }
        return driveFolder?.appendingPathComponent(Self.driveSubfolder, isDirectory: true)
    }

    /// Where a new recording should go. Falls back to the iPhone (with a message) when the drive
    /// was chosen but isn't available.
    func recordingTarget(preferDrive: Bool) -> (root: URL, onDrive: Bool, warning: String?) {
        guard preferDrive else { return (Self.internalRoot, false, nil) }
        if driveFolder == nil { resolveBookmark() }
        if let root = driveRecordingsRoot, isDriveAvailable {
            return (root, true, nil)
        }
        let why = driveFolder == nil && UserDefaults.standard.data(forKey: Self.bookmarkKey) == nil
            ? "No drive folder chosen" : "Drive not connected"
        return (Self.internalRoot, false, "\(why): recording to the iPhone instead.")
    }

    /// Whether a recording folder on the drive is still there (the drive could be unplugged mid-game).
    static func isReachable(_ folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.path)
    }

    static func freeSpaceGB(at url: URL) -> Double? {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            return Double(important) / 1_000_000_000
        }
        if let plain = values.volumeAvailableCapacity { return Double(plain) / 1_000_000_000 }
        return nil
    }

    // MARK: - Private

    private func resolveBookmark() {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            // Typically: the drive isn't plugged in right now. Keep the bookmark for later.
            return
        }
        stopAccessing()
        if url.startAccessingSecurityScopedResource() { accessing = url }
        if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(fresh, forKey: Self.bookmarkKey)
        }
        driveFolder = url
        let volume = (try? url.resourceValues(forKeys: [.volumeNameKey]))?.volumeName
        driveFolderName = [volume, url.lastPathComponent].compactMap { $0 }.joined(separator: " › ")
    }

    private func stopAccessing() {
        accessing?.stopAccessingSecurityScopedResource()
        accessing = nil
    }

    /// Moves the files of an iPhone "…-continued" folder (written after the drive was unplugged)
    /// into the matching recording folder on the drive, so the whole game is in one place again.
    func moveContinuation(_ continued: URL) throws -> URL {
        guard let driveRoot = driveRecordingsRoot, isDriveAvailable else {
            throw NSError(domain: "BaseballCam", code: 2, userInfo: [NSLocalizedDescriptionKey: "Connect the drive first."])
        }
        let name = continued.lastPathComponent.replacingOccurrences(of: RecordingSession.continuedSuffix, with: "")
        let target = driveRoot.appendingPathComponent(name, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        for file in try fm.contentsOfDirectory(at: continued, includingPropertiesForKeys: nil) {
            let dest = target.appendingPathComponent(file.lastPathComponent)
            if fm.fileExists(atPath: dest.path) {
                // switches.json/session.json written at stop are complete: they replace the drive's copies.
                guard ["switches.json", "session.json"].contains(file.lastPathComponent) else { continue }
                try fm.removeItem(at: dest)
            }
            try fm.copyItem(at: file, to: dest)
        }
        try fm.removeItem(at: continued)
        return target
    }
}
