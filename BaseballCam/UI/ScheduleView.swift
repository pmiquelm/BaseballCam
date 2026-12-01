import SwiftUI

/// Pick a start time; the app starts recording/streaming by itself.
struct ScheduleView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ScheduleSettings()
    @State private var problem: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                if model.settings.schedule.armed {
                    Section {
                        LabeledContent("Starts", value: model.settings.schedule.startAt.formatted(date: .abbreviated, time: .shortened))
                        Button("Cancel scheduled start", role: .destructive) {
                            model.scheduler.cancel()
                        }
                    }
                }

                Section {
                    DatePicker("Start at", selection: $draft.startAt, in: Date()...)
                    Toggle("Record", isOn: $draft.record)
                    Toggle("Stream to YouTube", isOn: $draft.stream)
                    Picker("Stop automatically", selection: $draft.stopAfterHours) {
                        Text("Never").tag(0.0)
                        Text("after 1.5 h").tag(1.5)
                        Text("after 2 h").tag(2.0)
                        Text("after 2.5 h").tag(2.5)
                        Text("after 3 h").tag(3.0)
                        Text("after 4 h").tag(4.0)
                    }
                } footer: {
                    Text("Tip: set this a few minutes before first pitch. Warm-up and the stream delay come on top.")
                }

                Section {
                    Toggle("Standby while waiting", isOn: $draft.standby)
                    Stepper("Cameras on \(Int(draft.warmUpMinutes)) min before", value: $draft.warmUpMinutes, in: 1...15)
                } footer: {
                    Text("Standby turns the cameras off and blacks out the screen until warm-up, so 30 minutes of waiting costs almost no battery or heat. Frame the shot first, then arm. You can wake it any time to check.")
                }

                let warnings = model.scheduler.warnings(for: draft)
                if !warnings.isEmpty {
                    Section("Before you leave it") {
                        ForEach(warnings, id: \.self) { Text($0).font(.callout) }
                    }
                }

                if draft.stream && model.youtube.isSignedIn {
                    Section {
                        TextField("e.g. Tigers vs Bears", text: $draft.title)
                    } header: {
                        Text("Title on YouTube")
                    } footer: {
                        Text("Arming creates this game on your YouTube channel, ready to go live at the start time. Cancelling the start deletes it again.")
                    }
                } else if draft.stream {
                    Section {
                        Text("Going live sends the stream to your stream key. To give each game its own title, sign in with Google in Settings › YouTube live. Or schedule the broadcast in YouTube Studio for the same time with Auto-start on.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }

                if let problem {
                    Section { Text(problem).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Scheduled start")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if busy {
                        ProgressView()
                    } else {
                        Button(model.settings.schedule.armed ? "Update" : "Arm") {
                            Task { await armTapped() }
                        }
                    }
                }
            }
            .onAppear {
                draft = model.settings.schedule
                if !draft.armed || draft.startAt < Date() {
                    // Default: next quarter hour at least 30 minutes away.
                    let t = Date().addingTimeInterval(30 * 60).timeIntervalSinceReferenceDate
                    draft.startAt = Date(timeIntervalSinceReferenceDate: (t / 900).rounded(.up) * 900)
                }
                if !draft.armed || draft.title.isEmpty { draft.title = model.suggestedTitle(for: draft.startAt) }
            }
        }
    }

    /// Creates (or re-creates) the game on YouTube when signed in, then arms.
    @MainActor private func armTapped() async {
        if let p = model.scheduler.check(draft) { problem = p; return }
        var s = draft
        s.title = s.title.trimmingCharacters(in: .whitespacesAndNewlines)
        s.broadcastID = nil
        if s.stream && model.youtube.isSignedIn {
            busy = true
            do {
                s.broadcastID = try await model.youtube.createBroadcast(
                    title: s.title, start: s.startAt, streamKey: model.settings.stream.streamKey)
            } catch {
                busy = false
                problem = error.localizedDescription
                return
            }
            busy = false
            if !s.title.isEmpty { model.settings.youtube.lastTitle = s.title }
        }
        problem = model.scheduler.arm(s)
        if problem == nil {
            dismiss()
        } else if let id = s.broadcastID {
            Task { await model.youtube.delete(id) }
        }
    }
}

/// Countdown banner, standby screen and auto-stop notice on the main screen.
struct ScheduleOverlay: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var scheduler: GameScheduler

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            content
        }
    }

    @ViewBuilder private var content: some View {
        let s = model.settings.schedule
        let what = [s.record ? "record" : nil, s.stream ? "stream" : nil].compactMap { $0 }.joined(separator: " + ")
        if s.armed && scheduler.phase == .standby {
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: 14) {
                    Text("Standby").font(.headline).foregroundStyle(.gray)
                    Text(countdownText(s.startAt)).font(.system(size: 64, weight: .thin).monospacedDigit())
                    Text("\(what) at \(s.startAt.formatted(date: .omitted, time: .shortened)) · cameras on \(Int(s.warmUpMinutes)) min before")
                        .font(.callout).foregroundStyle(.gray)
                    HStack(spacing: 16) {
                        Button("Wake now") { scheduler.wakeEarly() }
                            .buttonStyle(.bordered)
                        Button("Cancel", role: .destructive) { scheduler.cancel() }
                            .buttonStyle(.bordered)
                    }
                    .padding(.top, 8)
                }
                .foregroundStyle(Color(white: 0.6))
            }
        } else if s.armed {
            HStack(spacing: 10) {
                Image(systemName: "clock")
                Text("\(what) starts in \(countdownText(s.startAt))").monospacedDigit()
                Button("Cancel") { scheduler.cancel() }.font(.caption.bold())
            }
            .font(.callout.bold())
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.orange.opacity(0.85), in: Capsule())
            .foregroundStyle(.black)
            .frame(maxHeight: .infinity, alignment: .top)
            .padding(.top, 64)
        } else if let stop = scheduler.autoStopAt {
            Text("Auto-stop at \(stop.formatted(date: .omitted, time: .shortened))")
                .font(.caption.bold())
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(.black.opacity(0.5), in: Capsule())
                .foregroundStyle(.white)
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, 64)
        }
    }

    private func countdownText(_ date: Date) -> String {
        let s = max(0, Int(date.timeIntervalSinceNow.rounded(.up)))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}
