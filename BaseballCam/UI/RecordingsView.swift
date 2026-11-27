import SwiftUI

struct RecordingItem: Identifiable {
    let url: URL
    let files: [URL]
    let sizeBytes: Int64
    let onDrive: Bool
    var id: URL { url }
    var name: String { url.lastPathComponent }
    /// Written to the iPhone after the drive was unplugged mid-game.
    var isContinuation: Bool { !onDrive && name.hasSuffix(RecordingSession.continuedSuffix) }
}

/// Lists saved recordings on the iPhone and on the external drive.
/// iPhone recordings are also in the Files app under On My iPhone › BaseballCam › Recordings.
struct RecordingsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var items: [RecordingItem] = []
    @State private var busy: URL?
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                if items.isEmpty {
                    Text("No recordings yet.").foregroundStyle(.secondary)
                }
                if let message {
                    Text(message).font(.callout)
                }
                ForEach(items) { item in
                    Section {
                        if item.isContinuation {
                            continuationRow(item)
                        }
                        ForEach(item.files, id: \.self) { file in
                            ShareLink(item: file) {
                                HStack {
                                    Image(systemName: icon(for: file))
                                    Text(file.lastPathComponent)
                                    Spacer()
                                    Text(byteString(fileSize(file))).foregroundStyle(.secondary).font(.caption)
                                }
                            }
                        }
                    } header: {
                        HStack {
                            Image(systemName: item.onDrive ? "externaldrive" : "iphone")
                            Text(item.name)
                            Spacer()
                            Text(byteString(item.sizeBytes))
                        }
                    }
                    .swipeActions { Button("Delete", role: .destructive) { delete(item) } }
                    .contextMenu { Button("Delete recording", role: .destructive) { delete(item) } }
                }
            }
            .navigationTitle("Recordings")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear(perform: reload)
            .safeAreaInset(edge: .bottom) {
                Text("Tip: in the Files app, recordings are under On My iPhone › BaseballCam, or in \"\(StorageLocation.driveSubfolder)\" on the drive. Plug the drive into the Mac to export.")
                    .font(.footnote).foregroundStyle(.secondary).padding()
            }
        }
    }

    @ViewBuilder
    private func continuationRow(_ item: RecordingItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("The drive was unplugged during this game. These files are the rest of it.")
                .font(.footnote)
            if busy == item.url {
                ProgressView("Moving to drive…")
            } else {
                Button("Move to drive (join with the start of the game)") { moveToDrive(item) }
                    .disabled(!model.storage.isDriveAvailable)
                if !model.storage.isDriveAvailable {
                    Text("Connect the drive to move them.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func reload() {
        var all: [RecordingItem] = list(root: StorageLocation.internalRoot, onDrive: false)
        if model.storage.isDriveAvailable, let driveRoot = model.storage.driveRecordingsRoot {
            all += list(root: driveRoot, onDrive: true)
        }
        items = all.sorted { $0.name > $1.name }
    }

    private func list(root: URL, onDrive: Bool) -> [RecordingItem] {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders
            .filter { $0.hasDirectoryPath }
            .map { folder in
                let files = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                return RecordingItem(url: folder, files: files, sizeBytes: files.map(fileSize).reduce(0, +), onDrive: onDrive)
            }
    }

    private func moveToDrive(_ item: RecordingItem) {
        busy = item.url
        let storage = model.storage
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try storage.moveContinuation(item.url) }
            DispatchQueue.main.async {
                busy = nil
                switch result {
                case .success(let target): message = "Moved. The whole game is now in \(target.lastPathComponent) on the drive."
                case .failure(let error): message = "Couldn't move: \(error.localizedDescription)"
                }
                reload()
            }
        }
    }

    private func delete(_ item: RecordingItem) {
        try? FileManager.default.removeItem(at: item.url)
        reload()
    }

    private func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    private func byteString(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func icon(for url: URL) -> String {
        switch url.pathExtension {
        case "mov": return "film"
        case "json", "jsonl": return "doc.text"
        default: return "doc"
        }
    }
}
