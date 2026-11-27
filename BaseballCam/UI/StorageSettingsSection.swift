import SwiftUI
import UniformTypeIdentifiers

/// Settings › Recording location: iPhone storage or a folder on an external USB-C drive.
struct StorageSettingsSection: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var storage: StorageLocation
    @State private var picking = false
    @State private var error: String?

    var body: some View {
        Section {
            Toggle("Record to external drive", isOn: $model.settings.recordToDrive)
                .disabled(model.isRecording)
            if let name = storage.driveFolderName {
                LabeledContent("Folder", value: name)
                LabeledContent("Status", value: storage.isDriveAvailable ? "Connected" : "Not connected")
                if let root = storage.driveRecordingsRoot, storage.isDriveAvailable,
                   let free = StorageLocation.freeSpaceGB(at: root) {
                    LabeledContent("Free on drive", value: String(format: "%.0f GB", free))
                }
            }
            Button(storage.driveFolderName == nil ? "Choose drive folder…" : "Choose a different folder…") { picking = true }
                .disabled(model.isRecording)
            if storage.driveFolderName != nil {
                Button("Forget drive folder", role: .destructive) {
                    storage.clearDriveFolder()
                    model.settings.recordToDrive = false
                }
                .disabled(model.isRecording)
            }
            if let error { Text(error).foregroundStyle(.red).font(.footnote) }
        } header: {
            Text("Recording location")
        } footer: {
            Text("Plug the SSD in (through a USB-C hub with power pass-through, to charge at the same time), then choose a folder on it. Recordings go into \"\(StorageLocation.driveSubfolder)\" there. If the drive isn't connected when you start, the app records to the iPhone instead. If it gets unplugged during a game, recording continues on the iPhone; afterwards use Recordings › Move to drive to put the game back together. Format the drive as exFAT (Mac + Windows) or APFS.")
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                do {
                    try storage.setDriveFolder(url)
                    model.settings.recordToDrive = true
                    error = storage.isDriveAvailable ? nil : "Can't write to that folder. Pick a folder on the external drive."
                } catch {
                    self.error = "Couldn't remember that folder: \(error.localizedDescription)"
                }
            case .failure(let e):
                error = e.localizedDescription
            }
        }
    }
}
