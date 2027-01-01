import SwiftUI

/// Settings: one row per area, each opening its own page.
struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    row(.cameras, value: model.settings.cameraSetup.label)
                    row(.storage, value: model.settings.recordToDrive ? "External drive" : "iPhone")
                    row(.stream, value: model.settings.stream.streamKey.isEmpty ? "Not set up" : "\(model.settings.stream.height)p")
                    row(.radar, value: model.settings.radar.enabled ? (model.settings.radar.deviceName.isEmpty ? "On" : model.settings.radar.deviceName) : "Off")
                    row(.liveScore, value: model.settings.liveScore.enabled ? "On" : "Off")
                    row(.director, value: model.configuration?.single == nil ? "Auto switching" : "Off (one camera)")
                }
                Section {
                    row(.device, value: model.configuration?.format.description ?? "")
                    row(.speedTest, value: "")
                }
            }
            .navigationTitle("Settings")
            .navigationDestination(for: SettingsPage.self) { SettingsPageView(page: $0) }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .onAppear { OrientationLock.set([.landscapeRight, .portrait]) }
        .onDisappear { OrientationLock.set(.landscapeRight) }
    }

    private func row(_ page: SettingsPage, value: String) -> some View {
        NavigationLink(value: page) {
            LabeledContent {
                Text(value).lineLimit(1)
            } label: {
                Label(page.title, systemImage: page.icon)
            }
        }
    }
}

enum SettingsPage: Hashable, CaseIterable {
    case cameras, storage, stream, radar, liveScore, director, device, speedTest

    var title: String {
        switch self {
        case .cameras: return "Cameras"
        case .storage: return "Recording location"
        case .stream: return "YouTube live"
        case .radar: return "Pitch radar"
        case .liveScore: return "Live score"
        case .director: return "Auto director"
        case .device: return "Device info"
        case .speedTest: return "Speed test"
        }
    }

    var icon: String {
        switch self {
        case .cameras: return "camera"
        case .storage: return "externaldrive"
        case .stream: return "antenna.radiowaves.left.and.right"
        case .radar: return "speedometer"
        case .liveScore: return "sportscourt"
        case .director: return "wand.and.stars"
        case .device: return "info.circle"
        case .speedTest: return "gauge.with.needle"
        }
    }
}

/// One settings page. Its own view (not a closure in SettingsView), so it updates live.
struct SettingsPageView: View {
    @EnvironmentObject var model: AppModel
    let page: SettingsPage

    var body: some View {
        Form {
            switch page {
            case .cameras: cameraSection
            case .storage: StorageSettingsSection(storage: model.storage)
            case .stream:
                YouTubeAccountSection(account: model.youtube)
                streamSection
            case .radar: RadarSettingsSection()
            case .liveScore: LiveScoreSettingsSection(client: model.liveScore, outbox: model.sheetOutbox)
            case .director: directorSection
            case .device: infoSection
            case .speedTest: SpeedTestSection(runner: model.speedTest)
            }
        }
        .navigationTitle(page.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Stream

    private var streamSection: some View {
        Section {
            Picker("Resolution", selection: Binding(
                get: { model.settings.stream.height },
                set: { h in
                    model.settings.stream.height = h
                    model.settings.stream.width = h * 16 / 9
                }
            )) {
                Text("720p").tag(720)
                Text("1080p").tag(1080)
            }
            Stepper(value: $model.settings.stream.videoBitrateKbps, in: 1500...12000, step: 500) {
                Text("Video bitrate: \(model.settings.stream.videoBitrateKbps) kbps")
            }
            Toggle("Auto-reconnect", isOn: $model.settings.stream.autoReconnect)
            sliderRow("Stream delay (s)", value: $model.settings.stream.delaySeconds, range: 0...8, format: "%.1f")
            if model.settings.stream.delaySeconds > 0 {
                let mb = StreamDelayBuffer.estimatedMemoryMB(
                    delay: model.settings.stream.delaySeconds,
                    fps: model.configuration?.format.fps ?? 30,
                    width: model.settings.stream.width, height: model.settings.stream.height)
                LabeledContent("Delay buffer memory", value: String(format: "≈%.0f MB", mb))
            }
            if model.settings.stream.delaySeconds < model.requiredStreamDelay {
                Text(String(format: "With less than %.1f s of delay, some cuts on the stream will be late and vetoed false alarms will flash on screen.", model.requiredStreamDelay))
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("Stream quality")
        } footer: {
            Text("The stream sends whichever camera the director picked. With a delay, the stream keeps both cameras for a few seconds and cuts using hindsight: exactly where the play started, with false alarms removed. Changes apply the next time you go live.")
        }
    }

    // MARK: - Camera

    private var cameraSection: some View {
        Section {
            Picker("Record", selection: $model.settings.cameraSetup) {
                ForEach(CameraSetup.allCases) { Text($0.label).tag($0) }
            }
            .disabled(model.isRecording || model.isStreaming)
            Picker("Wide lens", selection: $model.settings.wideLens) {
                ForEach(WideLensPreference.allCases) { Text($0.label).tag($0) }
            }
            .disabled(model.isRecording)
            Picker("Quality", selection: $model.settings.quality) {
                ForEach(QualityPreference.allCases) { Text($0.label).tag($0) }
            }
            .disabled(model.isRecording)
            sliderRow("Wide digital zoom", value: $model.settings.wideZoom, range: 1...3, format: "%.1fx")
            sliderRow("Zoom digital zoom", value: $model.settings.teleZoom, range: 1...4, format: "%.1fx")
            Toggle("Lower quality automatically when hot", isOn: $model.settings.thermal.enabled)
            Picker("Lowest frame rate", selection: $model.settings.thermal.minFPS) {
                Text("24 fps").tag(24.0)
                Text("30 fps").tag(30.0)
            }
            Picker("Lowest resolution", selection: $model.settings.thermal.minHeight) {
                Text("720p").tag(Int32(720))
                Text("1080p").tag(Int32(1080))
            }
        } header: {
            Text("Cameras")
        } footer: {
            Text("Record both cameras with automatic switching, or just one (wide or zoom) for a single file, less heat and storage, and no switching. With one camera, the other camera's settings are ignored. Digital zoom is applied before recording, so it is baked into the files. Cameras, lens and quality can't be changed while recording (or streaming, for Record). When the phone gets hot, the app first halves the Vision analysis rate and dims the screen, then lowers frame rate (zoom camera first, then wide), then resolution (same order). Quality comes back after the phone has cooled down. Files stay one continuous recording; changes are logged to events.jsonl.")
        }
    }

    // MARK: - Director

    @ViewBuilder private var directorSection: some View {
        Section {
            Toggle("Decide once per pitch (trial)", isOn: $model.settings.cutByPitch)
        } footer: {
            Text("A new director that works on its own; the old one is switched off. It finds each pitch, looks at how people move in the 2.5 seconds after it, and opens wide just after contact if there's a play. Without a pitch it stays on zoom, also in the first minute or two, while it looks for the pitcher. Works while recording or live, with both cameras.")
        }
        Section {
            Picker("Between plays", selection: $model.settings.director.restingCamera) {
                Text("Zoom").tag(CameraRole.tele)
                Text("Wide").tag(CameraRole.wide)
            }
            if !model.settings.cutByPitch {
                sliderRow("Motion trigger (× baseline)", value: $model.settings.director.actionMotionRatio, range: 1.5...6, format: "%.1f")
                sliderRow("Trigger hold (s)", value: $model.settings.director.triggerHold, range: 0.1...2, format: "%.1f")
                sliderRow("Calm before zoom back (s)", value: $model.settings.director.settleHold, range: 1...10, format: "%.1f")
                sliderRow("Min wide shot (s)", value: $model.settings.director.minWideDuration, range: 1...15, format: "%.0f")
                sliderRow("Min shot length (s)", value: $model.settings.director.minShotDuration, range: 0.5...6, format: "%.1f")
                sliderRow("Ignore top of frame", value: $model.settings.director.ignoreTopFraction, range: 0...0.6, format: "%.2f")
                sliderRow("Runner speed (body heights/s)", value: $model.settings.director.runnerSpeed, range: 0.5...4, format: "%.1f")
                Stepper("Runners to trigger: \(model.settings.director.actionMovers)", value: $model.settings.director.actionMovers, in: 1...5)
                sliderRow("Ignore brief dropouts (s)", value: $model.settings.director.dropoutTolerance, range: 0...1, format: "%.1f")
                Toggle("Identify players (pitcher, catcher, umpire, batter)", isOn: $model.settings.director.identifyRoles)
                sliderRow("False-alarm veto window (s)", value: $model.settings.director.vetoWindow, range: 0...3, format: "%.1f")
                Button("Reset director defaults") { model.settings.director = DirectorConfig() }
            }
        } header: {
            Text("Auto director")
        } footer: {
            if !model.settings.cutByPitch {
                Text("The director watches the wide camera. A sustained burst of motion or several people running switches to wide; after things stay calm it goes back. Runner speed is measured in each person's own body heights per second, so it means the same near the plate and in the outfield (walking ≈ 0.8, jogging ≈ 1.7, sprinting ≈ 4.5). Brief dropouts, such as Vision losing a runner for a frame, don't restart the trigger or calm timers. Frames where the whole picture changes (camera shake, exposure jump) are ignored. Identify players learns where home plate and the mound are on its own and labels who is who in analysis.jsonl; it doesn't change the switching yet. Every analysed frame is saved to analysis.jsonl so you can tune these values later.")
            }
        }
    }

    // MARK: - Info

    private var infoSection: some View {
        Section("Device") {
            if let c = model.configuration {
                LabeledContent("Wide camera", value: c.pair.wide.localizedName)
                LabeledContent("Zoom camera", value: c.pair.tele.localizedName)
                LabeledContent("Optical zoom ratio", value: String(format: "≈%.1fx", c.opticalZoomRatio))
                LabeledContent("Format", value: c.format.description)
                if let w = model.cameraTiers[.wide], let z = model.cameraTiers[.tele] {
                    LabeledContent("Now", value: "Wide \(w.shortLabel) · Zoom \(z.shortLabel)")
                }
                if !model.thermalSteps.isEmpty {
                    LabeledContent("Heat savings active", value: model.thermalSteps.joined(separator: ", "))
                }
                LabeledContent("Hardware cost", value: String(format: "%.2f", c.hardwareCost))
                LabeledContent("Storage", value: String(format: "≈%.0f GB / hour (all files)", model.estimatedGBPerHour))
                LabeledContent("Free space", value: String(format: "%.0f GB", model.freeSpaceGB))
            } else {
                Text(model.setupError ?? "Cameras not configured yet")
            }
        }
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, format: String) -> some View {
        VStack(alignment: .leading) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: format, value.wrappedValue)).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
        }
    }
}
