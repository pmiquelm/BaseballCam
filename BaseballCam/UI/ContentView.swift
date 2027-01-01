import AVFoundation
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var showSettings = false
    @State private var showRecordings = false
    @State private var showSchedule = false
    @State private var confirmStop = false
    @State private var askTitle = false
    @State private var pickGame = false
    @State private var loadingGames = false
    @State private var title = ""

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if model.configuration != nil {
                DualPreviewView(
                    wideLayer: model.camera.widePreviewLayer,
                    teleLayer: model.camera.telePreviewLayer,
                    program: model.programCamera,
                    single: model.configuration?.single,
                    onTapPiP: { model.forceCamera($0) }
                )
                .ignoresSafeArea()
            } else if let error = model.setupError {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                    Text(error).multilineTextAlignment(.center)
                }
                .foregroundStyle(.white)
                .padding()
            } else {
                ProgressView("Starting cameras…").tint(.white).foregroundStyle(.white)
            }

            VStack {
                topBar
                Spacer()
                bottomBar
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            ScheduleOverlay(scheduler: model.scheduler)
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear { model.startCamera() }
        .sheet(isPresented: $showSettings) { SettingsView().environmentObject(model) }
        .sheet(isPresented: $showRecordings) { RecordingsView().environmentObject(model) }
        .sheet(isPresented: $showSchedule) { ScheduleView().environmentObject(model) }
        .confirmationDialog("Which game?", isPresented: $pickGame, titleVisibility: .visible) {
            ForEach(model.youtube.upcoming) { game in
                Button(game.label) { model.goLive(existing: game.id) }
            }
            Button("New video…") {
                title = model.suggestedTitle(for: Date())
                askTitle = true
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your live and upcoming videos on YouTube")
        }
        .alert("Title on YouTube", isPresented: $askTitle) {
            TextField("e.g. Tigers vs Bears", text: $title)
            Button("Go live") { model.goLive(title: title) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A new YouTube video for this game.")
        }
        .confirmationDialog("Stop recording?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button("Stop recording", role: .destructive) { model.stopRecording() }
        }
        .overlay(alignment: .center) {
            if let message = model.lastMessage {
                Text(message)
                    .font(.callout)
                    .padding(10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .onTapGesture { model.lastMessage = nil }
                    .task(id: message) {
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                        if model.lastMessage == message { model.lastMessage = nil }
                    }
            }
        }
    }

    // MARK: - Top

    private var topBar: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                if model.isRecording {
                    Label(timeString(model.elapsed), systemImage: "record.circle.fill")
                        .foregroundStyle(.red)
                        .font(.headline.monospacedDigit())
                } else if model.isFinishing {
                    Label("Saving…", systemImage: "hourglass")
                }
                streamBadge
                if model.settings.radar.enabled || !model.settings.radar.deviceIdentifier.isEmpty {
                    RadarStatusBadge(radar: model.radar, enabled: model.settings.radar.enabled)
                }
                if model.settings.liveScore.enabled {
                    LiveScoreBadge(client: model.liveScore)
                }
                SpeedTestBadge(runner: model.speedTest)
            }
            .padding(8)
            .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))

            Spacer()

            if let single = model.configuration?.single {
                Text("Single camera: \(single.label)")
                    .font(.callout.bold())
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(.black.opacity(0.45), in: Capsule())
            } else {
                Picker("Mode", selection: Binding(get: { model.mode }, set: { model.setMode($0) })) {
                    ForEach(DirectorMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 240)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 3) {
                if model.configuration?.single == nil {
                    HStack(spacing: 6) {
                        Text(model.programCamera.label).bold()
                        Text(model.playState == .action ? "BALL IN PLAY" : "resting")
                            .font(.caption.bold())
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(model.playState == .action ? Color.orange : Color.gray.opacity(0.6), in: Capsule())
                    }
                    MotionMeter(ratio: model.motionRatio, threshold: model.settings.director.actionMotionRatio)
                        .frame(width: 140, height: 6)
                    Text("people \(model.people) · running \(model.movers) · cuts \(model.switchCount)")
                        .font(.caption2.monospacedDigit())
                }
                if let pitch = model.lastPitch {
                    Text("Last pitch \(pitch)").font(.caption.bold().monospacedDigit())
                }
                healthLine
            }
            .padding(8)
            .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
        }
        .foregroundStyle(.white)
    }

    private var streamBadge: some View {
        let color: Color
        switch model.streamState {
        case .live: color = .red
        case .connecting, .reconnecting: color = .yellow
        case .failed: color = .orange
        case .idle: color = .gray
        }
        var text = model.streamState.label
        if model.streamState == .live, model.settings.stream.delaySeconds > 0 {
            text += String(format: " (%.0fs delay)", model.settings.stream.delaySeconds)
            if let onAir = model.onAirCamera { text += " · on air: \(onAir.label)" }
        }
        return Label(text, systemImage: "dot.radiowaves.left.and.right")
            .font(.caption.bold())
            .foregroundStyle(color)
            .lineLimit(2)
            .frame(maxWidth: 260, alignment: .leading)
    }

    private var healthLine: some View {
        let drops = model.droppedFrames.values.reduce(0, +)
        let warnThermal = model.thermal == .serious || model.thermal == .critical
        return HStack(spacing: 6) {
            if let w = model.cameraTiers[.wide], let z = model.cameraTiers[.tele] {
                Text(w == z ? w.shortLabel : "W \(w.shortLabel) · Z \(z.shortLabel)")
                    .foregroundStyle(model.thermalSteps.contains { $0.contains("→") } ? .orange : .white)
            }
            Text(String(format: "%.0f GB free · %@", model.freeSpaceGB, model.recordingLocationLabel))
            if drops > 0 { Text("drops \(drops)").foregroundStyle(.yellow) }
            if warnThermal { Text("HOT").foregroundStyle(.red).bold() }
        }
        .font(.caption2.monospacedDigit())
    }

    // MARK: - Bottom

    private var bottomBar: some View {
        HStack(spacing: 24) {
            Button { showRecordings = true } label: {
                Image(systemName: "folder").font(.title2)
            }
            .disabled(model.isRecording)

            Button { showSettings = true } label: {
                Image(systemName: "gearshape").font(.title2)
            }

            Button { showSchedule = true } label: {
                Image(systemName: model.settings.schedule.armed ? "clock.badge.checkmark" : "clock").font(.title2)
            }
            .disabled(model.isRecording)

            Spacer()

            Button {
                if model.isRecording { confirmStop = true } else { model.startRecording() }
            } label: {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 68, height: 68)
                    if model.isRecording {
                        RoundedRectangle(cornerRadius: 6).fill(.red).frame(width: 28, height: 28)
                    } else {
                        Circle().fill(.red).frame(width: 56, height: 56)
                    }
                }
            }
            // While live, recording can't be stopped on its own: every stream is also saved.
            .disabled(model.configuration == nil || model.isFinishing || (model.isRecording && model.isStreaming))

            Spacer()

            Button {
                if !isStreaming && model.asksForTitle {
                    loadingGames = true
                    Task {
                        await model.youtube.loadUpcoming()
                        loadingGames = false
                        if model.youtube.upcoming.isEmpty {
                            title = model.suggestedTitle(for: Date())
                            askTitle = true
                        } else {
                            pickGame = true
                        }
                    }
                } else if !isStreaming && model.youtube.isSignedIn {
                    model.goLive(title: "") // uses the scheduled game's broadcast
                } else {
                    model.toggleStreaming()
                }
            } label: {
                Label(model.isPreparingStream || loadingGames ? "Setting up…" : isStreaming ? "End stream" : "Go live",
                      systemImage: "antenna.radiowaves.left.and.right")
                    .font(.headline)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(isStreaming ? Color.red : Color.white.opacity(0.2), in: Capsule())
            }
            .disabled(model.configuration == nil || model.isPreparingStream || loadingGames)
        }
        .foregroundStyle(.white)
    }

    private var isStreaming: Bool {
        switch model.streamState {
        case .idle, .failed: return false
        default: return true
        }
    }

    private func timeString(_ seconds: Double) -> String {
        let s = Int(seconds)
        return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
    }
}

/// Radar connection on the main screen, so you know before the first pitch whether speeds will come in.
/// Tap it to look for the radar again.
struct RadarStatusBadge: View {
    @ObservedObject var radar: RadarManager
    let enabled: Bool

    var body: some View {
        let current = state
        Button { radar.connectSaved() } label: {
            Label(current.text, systemImage: "speedometer")
                .font(.caption.bold())
                .foregroundStyle(current.color)
                .lineLimit(1)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private var state: (text: String, color: Color) {
        guard enabled else { return ("Radar off", .gray) }
        switch radar.status {
        case .connected:
            let battery = radar.battery.map { " · battery \($0)%" } ?? ""
            return ("Radar connected" + battery, .green)
        case .loggingIn: return ("Radar: logging in…", .yellow)
        case .connecting: return ("Radar: connecting…", .yellow)
        case .searching: return ("Radar: looking… (switched on?)", .orange)
        case .scanning: return ("Radar: scanning…", .yellow)
        case .poweredOff: return ("Radar: Bluetooth off", .red)
        case .unauthorized: return ("Radar: Bluetooth not allowed", .red)
        case .idle: return ("Radar not connected · tap to retry", .red)
        }
    }
}

struct MotionMeter: View {
    let ratio: Double
    let threshold: Double

    var body: some View {
        GeometryReader { geo in
            let maxRatio = threshold * 2
            let fill = min(1, ratio / maxRatio)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.2))
                Capsule().fill(ratio >= threshold ? Color.orange : Color.green)
                    .frame(width: geo.size.width * fill)
                Rectangle().fill(.white).frame(width: 2)
                    .offset(x: geo.size.width * 0.5 - 1)
            }
        }
    }
}
