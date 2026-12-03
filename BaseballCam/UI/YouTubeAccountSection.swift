import SwiftUI
import UIKit

/// Settings › YouTube live, first section: the Google sign-in that lets the app create each game
/// on YouTube with its own title.
struct YouTubeAccountSection: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var account: YouTubeAccount

    var body: some View {
        Section {
            switch account.status {
            case .notSetUp:
                Text("The client ID under Advanced isn't valid.").font(.footnote).foregroundStyle(.orange)
            case .signedOut:
                Button("Sign in with Google") { account.signIn() }
            case .working:
                HStack { ProgressView(); Text("Connecting to YouTube…").foregroundStyle(.secondary) }
            case .signedIn(let channel):
                LabeledContent("Channel", value: channel)
                Button("Sign out", role: .destructive) { account.signOut() }
            case .failed(let message):
                Text(message).font(.footnote).foregroundStyle(.red)
                Button("Sign in with Google") { account.signIn() }
            }

            if account.isSignedIn {
                Picker("Privacy", selection: $model.settings.youtube.privacy) {
                    Text("Public").tag("public")
                    Text("Unlisted").tag("unlisted")
                    Text("Private").tag("private")
                }
                TextField("Description (every game)", text: $model.settings.youtube.description, axis: .vertical)
                    .lineLimit(2...6)
                keyStatus
                DisclosureGroup("Upcoming on YouTube (\(account.upcoming.count))") {
                    ForEach(account.upcoming) { Text($0.label).font(.footnote) }
                    Button("Refresh") { Task { await account.loadUpcoming() } }
                }
                if !account.streams.isEmpty {
                    Menu("Use a stream key from YouTube") {
                        ForEach(account.streams) { stream in
                            Button(stream.title) {
                                model.settings.stream.serverURL = stream.url
                                model.settings.stream.streamKey = stream.key
                            }
                        }
                    }
                }
            }

            DisclosureGroup("Advanced: your own Google project") {
                HStack {
                    TextField("Built-in client ID", text: $model.settings.youtube.clientID, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .lineLimit(1...3)
                        .font(.footnote.monospaced())
                    Button("Paste") {
                        if let text = UIPasteboard.general.string {
                            model.settings.youtube.clientID = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    .buttonStyle(.bordered)
                }
                if model.settings.youtube.usesOwnClient {
                    if model.settings.youtube.redirectScheme == nil {
                        Text("That isn't an iOS client ID. It ends in .apps.googleusercontent.com.")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    Button("Use the built-in one") { model.settings.youtube.clientID = "" }
                } else {
                    Text("Leave empty to use BaseballCam's own. Only needed to sign in through a Google Cloud project of your own (README › Game titles on YouTube).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Google sign-in")
        } footer: {
            Text("Signed in with Google, Go live and Scheduled start let you pick a game you scheduled in YouTube Studio (e.g. both games of a double-header, days ahead), or make a new one with its own title, privacy and description. It goes live by itself when the stream arrives and ends when you end the stream. Sign in with the Google account of the channel you stream to. Without signing in, the stream key's own settings in YouTube Studio are used.")
        }
    }

    @ViewBuilder private var keyStatus: some View {
        let key = model.settings.stream.streamKey
        if let match = account.streams.first(where: { $0.key == key }) {
            LabeledContent("Stream key", value: match.title)
        } else {
            Text(key.isEmpty ? "No stream key yet: pick one below." : "The stream key above isn't one of this channel's: pick one below.")
                .font(.footnote)
                .foregroundStyle(.orange)
        }
    }
}
