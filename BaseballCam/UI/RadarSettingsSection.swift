import SwiftUI

struct RadarSettingsSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Section {
            Picker("Radar type", selection: $model.settings.radar.kind) {
                ForEach(RadarKind.allCases) { Text($0.label).tag($0) }
            }
            NavigationLink(model.settings.radar.kind == .smartCoach ? "Find radar" : "Bluetooth explorer") {
                RadarExplorerView(radar: model.radar)
            }
            Toggle("Use radar", isOn: $model.settings.radar.enabled)
                .disabled(model.settings.radar.deviceIdentifier.isEmpty)
            LabeledContent("Radar", value: model.settings.radar.deviceName.isEmpty ? "None. Pick one in \(model.settings.radar.kind == .smartCoach ? "Find radar" : "the explorer")" : model.settings.radar.deviceName)
            RadarStatusRows(radar: model.radar)
            Toggle("Show speed on live stream", isOn: $model.settings.radar.showOnStream)
            Toggle("Show speed in saved video", isOn: $model.settings.radar.showInRecording)
            Stepper(String(format: "Show speed for %.0f s", model.settings.radar.badgeSeconds),
                    value: $model.settings.radar.badgeSeconds, in: 2...15)
            Stepper(String(format: "Speed appears %.2g s after the reading", model.settings.radar.speedDelay),
                    value: $model.settings.radar.speedDelay, in: 0...3, step: 0.25)
            if model.settings.liveScore.enabled {
                Stepper(String(format: "Count follows %.2g s later", model.settings.radar.countDelay),
                        value: $model.settings.radar.countDelay, in: 0...4, step: 0.25)
            }
        } header: {
            Text("Pitch radar")
        } footer: {
            if model.settings.radar.kind == .smartCoach {
                Text("Close the Pocket Radar app first: the radar takes one phone at a time. Then open Find radar, tap the SC-… radar and tap Use as my radar. There is no pairing code: the app logs in to the radar itself. Use the radar's Constant-on mode (hold MODE until it shows Con) so it measures every pitch. Speeds are saved to radar.jsonl in each recording. They can be shown on the live stream and drawn into the saved video (both cameras' files) right after each pitch. The speed appears a moment after the reading, once the ball has reached the catcher, and with a live score the new count shortly after it. Only pitches are shown: a second reading right after (the ball off the bat, the throw back) is saved but not shown.")
            } else {
                Text("Use the explorer and Tools/ble_decode.py to find which characteristic and format carry the speed, then enter them below. Speeds are saved to radar.jsonl in each recording. They can be shown on the live stream (with a stream delay, viewers see them at the right moment) and drawn into the saved video.")
            }
        }

        if model.settings.radar.kind == .generic {
            decoderSection
        }
    }

    private var decoderSection: some View {
        Section {
            TextField("Speed characteristic UUID (empty = any)", text: $model.settings.radar.characteristicUUID)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .font(.callout.monospaced())
            Picker("Format", selection: $model.settings.radar.decoder.format) {
                ForEach(RadarValueFormat.allCases) { Text($0.rawValue).tag($0) }
            }
            Stepper("Byte offset: \(model.settings.radar.decoder.offset)", value: $model.settings.radar.decoder.offset, in: 0...64)
            LabeledContent("Scale") {
                TextField("1", value: $model.settings.radar.decoder.scale, format: .number)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
            }
            TextField("Packet must start with (hex, optional)", text: $model.settings.radar.decoder.requiredPrefixHex)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.callout.monospaced())
            Picker("Unit", selection: $model.settings.radar.decoder.unit) {
                ForEach(SpeedUnit.allCases) { Text($0.label).tag($0) }
            }
            ForEach($model.settings.radar.initWrites) { $write in
                VStack(alignment: .leading) {
                    TextField("Characteristic UUID", text: $write.characteristicUUID)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.characters)
                    TextField("Hex bytes", text: $write.hex)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                    Toggle("With response", isOn: $write.withResponse).font(.caption)
                }
            }
            .onDelete { model.settings.radar.initWrites.remove(atOffsets: $0) }
            Button("Add start-up write") { model.settings.radar.initWrites.append(RadarInitWrite()) }
        } header: {
            Text("Radar decoder")
        } footer: {
            Text("Start-up writes are sent after connecting, for radars that only stream after a command.")
        }
    }
}

/// Live connection status (observes the radar itself, not just the settings).
private struct RadarStatusRows: View {
    @ObservedObject var radar: RadarManager

    var body: some View {
        LabeledContent("Status", value: radar.status.label)
        if !radar.detail.isEmpty {
            Text(radar.detail).font(.caption).foregroundStyle(.secondary)
        }
    }
}
