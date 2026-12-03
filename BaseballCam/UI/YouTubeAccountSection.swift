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
                streamKeyPicker
                DisclosureGroup("Upcoming on YouTube (\(account.upcoming.count))") {
                    ForEach(account.upcoming) { Text($0.label).font(.footnote) }
                    Button("Refresh") { Task { await account.loadUpcoming() } }
                }
            } else {
                // Not signed in: stream to a key pasted from YouTube Studio, with its own settings.
                TextField("Stream URL", text: $model.settings.stream.serverURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                SecureField("Stream key", text: $model.settings.stream.streamKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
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
            Text("Signed in with Google, Go live and Scheduled start let you pick a game you scheduled in YouTube Studio (e.g. both games of a double-header, days ahead), or make a new one with its own title, privacy and description. It goes live by itself when the stream arrives and ends when you end the stream. Sign in with the Google account of the channel you stream to: the stream goes to that channel's default stream key, unless you pick another. Signing out clears it, so a stream can never go to a channel you're no longer signed in to. Without signing in, paste a Stream URL and key from YouTube Studio (Go Live › Stream); that key's own settings are used.")
        }
    }

    /// The signed-in channel's stream keys; its default is picked automatically.
    @ViewBuilder private var streamKeyPicker: some View {
        if account.streams.isEmpty {
            Text("This channel has no stream key yet. In YouTube Studio, open Create › Go live once.")
                .font(.footnote)
                .foregroundStyle(.orange)
        } else {
            Picker("Stream key", selection: Binding(
                get: { model.settings.stream.streamKey },
                set: { key in
                    if let stream = account.streams.first(where: { $0.key == key }) { account.useStream(stream) }
                }
            )) {
                ForEach(account.streams) { stream in
                    Text(stream.isDefault ? "\(stream.title) (default)" : stream.title).tag(stream.key)
                }
            }
        }
    }
}
