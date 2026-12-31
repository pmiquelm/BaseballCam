import CoreTransferable
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Settings › Speed test: could this phone detect pitches live?
struct SpeedTestSection: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var runner: SpeedTestRunner
    @State private var clipLoad = PitchLoad.middle.id
    @State private var liveLoad = PitchLoad.middle.id
    @State private var minutes = 10.0
    @State private var clipFilms = true
    @State private var photo: PhotosPickerItem?
    @State private var fetching = false
    @State private var pickFile = false
    @State private var pickProblem: String?

    var body: some View {
        if runner.running != nil || fetching { runningSection }
        if let problem = pickProblem ?? runner.problem {
            Section { Text(problem).foregroundStyle(.orange) }
        }
        if runner.running == nil && !fetching {
            if runner.isWarm {
                Section { Label("The phone is warm. Let it cool down first for a fair result.", systemImage: "thermometer.medium").foregroundStyle(.orange) }
            }
            clipSection
            filmingSection
        }
        if let result = runner.result, runner.running != .clip { ResultSection(result: result, file: nil) }
        if runner.running == nil, !runner.files.isEmpty { filesSection }
    }

    private var runningSection: some View {
        Section {
            if fetching {
                ProgressView("Getting the clip…")
            } else {
                if runner.running == .clip || minutes > 0 { ProgressView(value: runner.progress) }
                Text(runner.status).monospacedDigit()
                if runner.running == .clip {
                    Button("Stop", role: .destructive) { runner.cancelClip() }
                } else {
                    Button("Stop the test", role: .destructive) { runner.stopFilming() }
                }
            }
        } footer: {
            Text(runner.running == .filming
                 ? "You can close Settings: the test goes on, and the main screen shows it."
                 : "Keep the app open. The cameras are off until it's done.")
        }
    }

    private var clipSection: some View {
        Section {
            versionPicker($clipLoad, PitchLoad.detectors)
            Picker("Cameras", selection: $clipFilms) {
                Text("Filming, as in a game").tag(true)
                Text("Off, to compare with the Mac").tag(false)
            }
            if clipFilms { lengthPicker }
            PhotosPicker(selection: $photo, matching: .videos, preferredItemEncoding: .current) { Label("Pick a clip from Photos", systemImage: "photo") }
                .onChange(of: photo) { _, item in if let item { fetch(item) } }
            Button { pickFile = true } label: { Label("Pick a clip from Files", systemImage: "folder") }
                .fileImporter(isPresented: $pickFile, allowedContentTypes: [.movie]) { picked in
                    pickProblem = nil
                    switch picked {
                    case .success(let url): start(url)
                    case .failure(let error): pickProblem = error.localizedDescription
                    }
                }
        } header: {
            Text("1. On a saved clip")
        } footer: {
            Text(clipFilms
                 ? "Records with the cameras as in a game, while pitch detection's work is done on the clip, played at normal speed and repeated if it's short. The test starts, and stops, the recording. Unplug the phone, or the battery says nothing."
                 : "Times each step of pitch detection, then runs all of it on up to 10 minutes of the clip, as fast as the phone can. Use a clip that's also on the Mac.")
        }
    }

    private var filmingSection: some View {
        Section {
            versionPicker($liveLoad, [PitchLoad.off] + PitchLoad.detectors)
            lengthPicker
            Button { runner.startFilming(load(liveLoad), minutes: minutes > 0 ? minutes : nil) } label: {
                Label(model.isRecording ? "Start the test" : "Start recording and the test", systemImage: "record.circle")
            }
            .disabled(model.configuration == nil || model.isFinishing)
        } header: {
            Text("2. On the cameras' picture")
        } footer: {
            Text("Films as in a game, with pitch detection's work on top, and notes speed, heat, lost frames and battery. Unplug the phone, or the battery says nothing. “Filming only” is the same without the detection, to see what the detection adds. Nothing is detected or shown: only the work is done.")
        }
    }

    @ViewBuilder
    private var lengthPicker: some View {
        Picker("For", selection: $minutes) {
            Text("10 minutes").tag(10.0)
            Text("1 hour").tag(60.0)
            Text("Until I stop it").tag(0.0)
        }
        if !model.isRecording, minutes > 0 {
            let needed = model.estimatedGBPerHour * minutes / 60
            Text(String(format: "Needs about %.0f GB of %.0f GB free", needed, model.freeSpaceGB))
                .font(.footnote).foregroundStyle(needed > model.freeSpaceGB * 0.9 ? .orange : .secondary)
        }
    }

    private func start(_ url: URL) {
        if clipFilms {
            runner.startFilming(load(clipLoad), minutes: minutes > 0 ? minutes : nil, clip: url)
        } else {
            runner.runClip(url, load: load(clipLoad))
        }
    }

    private var filesSection: some View {
        Section {
            ForEach(runner.files, id: \.self) { file in
                NavigationLink(file.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "speedtest-", with: "")) {
                    Form {
                        if let r = try? SpeedResult.read(file) { ResultSection(result: r, file: file) } else { Text("Can't read this result.") }
                    }
                    .navigationTitle("Result")
                    .navigationBarTitleDisplayMode(.inline)
                }
                .swipeActions { Button("Delete", role: .destructive) { runner.delete(file) } }
            }
        } header: {
            Text("Results")
        } footer: {
            Text("Open one to share it. They're also in the Files app: On My iPhone › BaseballCam › SpeedTest.")
        }
    }

    private func versionPicker(_ selection: Binding<String>, _ loads: [PitchLoad]) -> some View {
        Picker("Version", selection: selection) { ForEach(loads) { Text($0.label).tag($0.id) } }
    }

    private func load(_ id: String) -> PitchLoad { ([PitchLoad.off] + PitchLoad.detectors).first { $0.id == id } ?? .middle }

    private func fetch(_ item: PhotosPickerItem) {
        pickProblem = nil
        fetching = true
        Task { @MainActor in
            defer { fetching = false; photo = nil }
            do {
                guard let movie = try await item.loadTransferable(type: PickedMovie.self) else { pickProblem = "Photos didn't hand over that clip."; return }
                start(movie.url)
            } catch { pickProblem = error.localizedDescription }
        }
    }
}

private struct ResultSection: View {
    let result: SpeedResult
    let file: URL?

    var body: some View {
        Section {
            Text(result.summary).font(.caption.monospaced()).textSelection(.enabled)
            Button { UIPasteboard.general.string = result.summary } label: { Label("Copy", systemImage: "doc.on.doc") }
            if let file { ShareLink(item: file) { Label("Share the file", systemImage: "square.and.arrow.up") } }
        } header: {
            Text(result.finished ? "Result" : "So far")
        }
    }
}

/// A video from Photos, as the original file, in one temporary place (the next one replaces it).
private struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SpeedTestClip", isDirectory: true)
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent(received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedMovie(url: copy)
        }
    }
}

/// On the main screen while a test runs.
struct SpeedTestBadge: View {
    @ObservedObject var runner: SpeedTestRunner

    var body: some View {
        if runner.running == .filming {
            Label("Speed test \(runner.status)", systemImage: "gauge.with.needle")
                .font(.caption.bold().monospacedDigit())
                .foregroundStyle(.cyan)
                .lineLimit(1)
        }
    }
}
