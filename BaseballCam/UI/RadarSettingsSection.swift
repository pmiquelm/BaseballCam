import SwiftUI

struct RadarSettingsSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Section {
            NavigationLink("Bluetooth explorer") { RadarExplorerView(radar: model.radar) }
            Toggle("Use radar", isOn: $model.settings.radar.enabled)
                .disabled(model.settings.radar.deviceIdentifier.isEmpty)
            LabeledContent("Radar", value: model.settings.radar.deviceName.isEmpty ? "None. Pick one in the explorer" : model.settings.radar.deviceName)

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
            Toggle("Show speed on live stream", isOn: $model.settings.radar.showOnStream)
            Stepper(String(format: "Show speed for %.0f s", model.settings.radar.badgeSeconds),
                    value: $model.settings.radar.badgeSeconds, in: 2...15)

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
            Text("Pitch radar")
        } footer: {
            Text("Use the explorer and Tools/ble_decode.py to find which characteristic and format carry the speed, then enter them here. Start-up writes are sent after connecting, for radars that only stream after a command. Speeds are saved to radar.jsonl in each recording and shown on the live stream right after the pitch (with a stream delay, viewers see it at the right moment).")
        }
    }
}
