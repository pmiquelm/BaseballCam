import SwiftUI
import UIKit

/// Settings › Live score: the PitchTracker team dashboard link, and what's coming in.
struct LiveScoreSettingsSection: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var client: LiveScoreClient

    var body: some View {
        Section {
            Toggle("Show the live score", isOn: $model.settings.liveScore.enabled)
            HStack {
                TextField("Team dashboard link", text: $model.settings.liveScore.link, axis: .vertical)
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
            } else if !model.settings.liveScore.link.isEmpty {
                Text("That isn't a PitchTracker team dashboard link. In PitchTracker: Settings › Team dashboard › Share link.")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            Toggle("Also in recordings", isOn: $model.settings.liveScore.showInRecording)
        } header: {
            Text("Live score")
        } footer: {
            Text("Shows the score, inning, count, outs, runners, pitcher and batter from PitchTracker on the stream, top left, with the pitch speed beside it. In PitchTracker, tick Live score on New game. A Live BP session can go on the stream too (Live on the stream on its setup): then the graphic shows LIVE BP, the team, the count, the pitcher and the batter with their line today. Paste the team dashboard link here (PitchTracker › Settings › Team dashboard › Share link): it can only read. Check the sheet code matches the one in PitchTracker's Settings. Also in recordings burns it into every frame of the files while a game is live, which costs some heat; leave it off to keep the files clean for editing. Every change is logged in events.jsonl either way.")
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
                if client.streamVideo != nil {
                    LabeledContent("Game video", value: client.videoLinked
                        ? "Linked on the team dashboard" : "Waiting for the scorer's next update")
                }
                if let delay = client.lastDelay {
                    LabeledContent("Tap to this phone", value: String(format: "%.1f s", delay))
                }
                if let contact = client.lastContact {
                    LabeledContent("Last answer", value: contact.formatted(date: .omitted, time: .standard))
                }
                Button("Check now") { client.refresh() }
            }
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
