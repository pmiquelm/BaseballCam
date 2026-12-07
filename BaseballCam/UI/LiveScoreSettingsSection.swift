import SwiftUI
import UIKit

/// Settings › Live score: the PitchTracker camera code (or a team dashboard link), what's coming in,
/// and the pitch speeds and video going to the sheet.
struct LiveScoreSettingsSection: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var client: LiveScoreClient
    @ObservedObject var outbox: SheetOutbox

    var body: some View {
        Section {
            Toggle("Show the live score", isOn: $model.settings.liveScore.enabled)
            HStack {
                TextField("Camera code", text: $model.settings.liveScore.link, axis: .vertical)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .lineLimit(1...3)
                    .font(.footnote.monospaced())
                Button("Paste") {
                    if let text = UIPasteboard.general.string {
                        model.settings.liveScore.link = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                .buttonStyle(.bordered)
            }
            if let link = ViewerLink.parse(model.settings.liveScore.link) {
                LabeledContent("Sheet code", value: link.sheetCode)
                    .font(.body.monospaced())
                if !link.isCamera {
                    Text("This is a team dashboard link: it reads the live score but can't send pitch speeds or the stream's video to the sheet. For those, paste the camera code instead (PitchTracker › Settings › Camera).")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            } else if !model.settings.liveScore.link.isEmpty {
                Text("That isn't a PitchTracker camera code. In PitchTracker: Settings › Camera (BaseballCam) › Share camera code.")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            Toggle("Also in recordings", isOn: $model.settings.liveScore.showInRecording)
        } header: {
            Text("Live score")
        } footer: {
            Text("Shows the score, inning, count, outs, runners, pitcher and batter from PitchTracker on the stream, top left, with the pitch speed beside it. In PitchTracker, tick Live score on New game. A Live BP session can go on the stream too (Live on the stream on its setup): then the graphic shows LIVE BP, the team, the count, the pitcher and the batter with their line today. Paste the camera code here (PitchTracker › Settings › Camera (BaseballCam) › Share camera code). With it this phone also sends each pitch's radar speed and the stream's YouTube video to the sheet, for the team dashboard; it can't add or change pitches. Check the sheet code matches the one in PitchTracker's Settings. Also in recordings burns it into every frame of the files while a game is live, which costs some heat; leave it off to keep the files clean for editing. Every change is logged in events.jsonl either way.")
        }

        if model.settings.liveScore.enabled {
            Section("Now") {
                LabeledContent("Status") {
                    Text(statusText).foregroundStyle(statusColor).multilineTextAlignment(.trailing)
                }
                if let state = client.state {
                    if let game = state.gameId, !game.isEmpty { LabeledContent("Game", value: game) }
                    if let preview = client.preview {
                        Image(decorative: preview, scale: 1)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 110)
                    }
                }
                if let delay = client.lastDelay {
                    LabeledContent("Tap to this phone", value: String(format: "%.1f s", delay))
                }
                if let contact = client.lastContact {
                    LabeledContent("Last answer", value: contact.formatted(date: .omitted, time: .standard))
                }
                Button("Check now") {
                    client.refresh()
                    outbox.retryNow()
                }
            }
        }

        if outbox.status != .off {
            Section {
                LabeledContent("Status") {
                    Text(outboxText).foregroundStyle(outboxColor).multilineTextAlignment(.trailing)
                }
                LabeledContent("Speeds waiting", value: "\(outbox.pending)")
                LabeledContent("Speeds sent", value: "\(outbox.sent)")
                if let at = outbox.lastSent {
                    LabeledContent("Last sent", value: at.formatted(date: .omitted, time: .standard))
                }
                if let video = outbox.videoResult {
                    LabeledContent("Game video", value: video == "linked" ? "Linked on the team dashboard" : "The game already has another video")
                }
            } header: {
                Text("To the sheet")
            } footer: {
                Text("Each pitch's radar speed goes to the sheet's PitchSpeeds tab with the pitch the scorer recorded, and the stream's video to its Videos tab. They wait on this phone until the sheet confirms them, so nothing is lost without a connection.")
            }
        }
    }

    private var outboxText: String {
        switch outbox.status {
        case .off: return "Off"
        case .idle: return outbox.pending > 0 ? "Waiting to send" : "Up to date"
        case .sending: return "Sending…"
        case .failed(let why): return why
        }
    }

    private var outboxColor: Color {
        switch outbox.status {
        case .failed: return .orange
        case .idle where outbox.pending == 0: return .green
        default: return .secondary
        }
    }

    private var statusText: String {
        switch client.status {
        case .off: return "Off"
        case .connecting: return "Connecting…"
        case .waiting(let why): return why
        case .live: return "Live"
        case .failed(let why): return why
        }
    }

    private var statusColor: Color {
        switch client.status {
        case .live: return .green
        case .failed: return .orange
        default: return .secondary
        }
    }
}

/// The live score on the camera screen: a small copy of the graphic, or why there isn't one.
struct LiveScoreBadge: View {
    @ObservedObject var client: LiveScoreClient

    var body: some View {
        switch client.status {
        case .live:
            if let preview = client.preview {
                Image(decorative: preview, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 200, maxHeight: 60, alignment: .leading)
            } else {
                label("Live score", color: .green)
            }
        case .failed(let why): label("Live score: \(why)", color: .orange)
        case .waiting(let why): label("Live score: \(why)", color: .gray)
        case .connecting: label("Live score: connecting…", color: .yellow)
        case .off: EmptyView()
        }
    }

    private func label(_ text: String, color: Color) -> some View {
        Label(text, systemImage: "sportscourt")
            .font(.caption.bold())
            .foregroundStyle(color)
            .lineLimit(2)
            .frame(maxWidth: 260, alignment: .leading)
    }
}
