import SwiftUI

struct RecordingItem: Identifiable {
    let url: URL
    let files: [URL]
    let sizeBytes: Int64
    var id: URL { url }
    var name: String { url.lastPathComponent }
}

/// Lists saved recordings. Files are also available in the Files app under
/// On My iPhone › BaseballCam › Recordings (easiest way to AirDrop them to the Mac).
struct RecordingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var items: [RecordingItem] = []

    var body: some View {
        NavigationStack {
            List {
                if items.isEmpty {
                    Text("No recordings yet.").foregroundStyle(.secondary)
                }
                ForEach(items) { item in
                    Section {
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
                Text("Tip: open the Files app → On My iPhone → BaseballCam to AirDrop whole folders.")
                    .font(.footnote).foregroundStyle(.secondary).padding()
            }
        }
    }

    private func reload() {
        let fm = FileManager.default
        let root = RecordingSession.recordingsRoot
        let folders = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        items = folders
            .filter { $0.hasDirectoryPath }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .map { folder in
                let files = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                return RecordingItem(url: folder, files: files, sizeBytes: files.map(fileSize).reduce(0, +))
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
