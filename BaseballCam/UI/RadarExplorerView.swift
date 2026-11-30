import SwiftUI
import UIKit

/// Protocol explorer for the radar: scan, connect, watch every characteristic, log bytes,
/// and mark what the radar's screen shows so Tools/ble_decode.py can find the encoding.
struct RadarExplorerView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var radar: RadarManager
    @State private var markerText = ""
    @State private var noteText = ""
    @State private var writeChar = ""
    @State private var writeHex = ""
    @State private var writeWithResponse = true
    @FocusState private var markerFocused: Bool

    var body: some View {
        List {
            Section {
                LabeledContent("Status", value: radar.status.label)
                if !radar.detail.isEmpty {
                    Text(radar.detail).font(.caption).foregroundStyle(.secondary)
                }
                if radar.status == .scanning {
                    Button("Stop scanning") { radar.stopScan() }
                } else {
                    Button("Scan for devices") { radar.startScan() }
                }
                if let connected = radar.connectedPeripheral {
                    Button("Use \(connected.name) as my radar") {
                        model.settings.radar.deviceIdentifier = connected.id.uuidString
                        model.settings.radar.deviceName = connected.name
                        if radar.isSmartCoachSession { model.settings.radar.enabled = true }
                    }
                    if radar.isSmartCoachSession {
                        HStack {
                            Button("Start measuring") { radar.setMeasuring(true) }
                            Spacer()
                            Button("Stop") { radar.setMeasuring(false) }
                        }
                        .buttonStyle(.bordered)
                        if let last = radar.lastSpeed {
                            Text(SpeedBadge.label(speed: last.speed, unit: last.unit)).font(.title.bold())
                        }
                    }
                    Button("Disconnect", role: .destructive) { radar.disconnect() }
                }
            } header: {
                Text("Connection")
            } footer: {
Text(model.settings.radar.kind == .smartCoach
                     ? "Force-quit the Pocket Radar app first: the radar accepts one phone at a time. A Smart Coach shows up as SC-…. There is no iOS pairing code: after connecting, the app logs in to the radar and the status changes to Connected."
                     : "Force-quit the radar's own app first: radars usually accept only one connection.")
            }

            if radar.status == .scanning {
                Section("Devices") {
                    ForEach(radar.discovered.prefix(30)) { d in
                        Button { radar.connect(d.id) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(d.name).bold(RadarManager.looksLikeRadar(d.name))
                                    if let sc = d.smartCoach {
                                        Text(sc.available ? "Smart Coach" : "Smart Coach · in use by another phone")
                                            .font(.caption).foregroundStyle(sc.available ? Color.green : Color.orange)
                                    }
                                    Spacer()
                                    Text("\(d.rssi) dBm").foregroundStyle(.secondary)
                                }
                                if !d.advertisement.isEmpty {
                                    Text(d.advertisement).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                        }
                    }
                }
            }

            Section {
                if radar.isCapturing {
                    Button("Stop capture", role: .destructive) { radar.stopCapture() }
                    HStack {
                        TextField("Radar shows…", text: $markerText)
                            .keyboardType(.decimalPad)
                            .focused($markerFocused)
                        Button("Log") {
                            if let v = Double(markerText.replacingOccurrences(of: ",", with: ".")) {
                                radar.addMarker(speed: v)
                                markerText = ""
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    HStack {
                        TextField("Note (e.g. 'pressed button')", text: $noteText)
                        Button("Add") { radar.addNote(noteText); noteText = "" }
                    }
                    Text("\(radar.markerCount) speeds logged").font(.caption).foregroundStyle(.secondary)
                } else {
                    Button("Start capture") { radar.startCapture() }
                }
                if let url = radar.captureURL {
                    ShareLink("Share capture file", item: url)
                }
            } header: {
                Text("Capture")
            } footer: {
                Text("While capturing, every byte is logged. Throw balls past the radar (a wall works) and after each one type the speed the radar shows and tap Log. Then run Tools/ble_decode.py on the capture file. 10+ different speeds work best.")
            }

            if !radar.characteristics.isEmpty {
                Section("Characteristics") {
                    ForEach(radar.characteristics) { c in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(c.uuid).font(.caption.monospaced()).lineLimit(1)
                                Spacer()
                                Text(c.properties).font(.caption2).foregroundStyle(.secondary)
                            }
                            if !c.lastHex.isEmpty {
                                Text(c.lastHex).font(.caption.monospaced()).foregroundStyle(recentlyUpdated(c) ? .orange : .primary)
                            }
                            Text("\(c.count) values").font(.caption2).foregroundStyle(.secondary)
                        }
                        .contextMenu {
                            Button("Copy UUID") { UIPasteboard.general.string = c.uuid }
                            Button("Use for speed") { model.settings.radar.characteristicUUID = c.uuid }
                            Button("Write to this") { writeChar = c.uuid }
                        }
                    }
                }

                Section {
                    TextField("Characteristic UUID", text: $writeChar).font(.caption.monospaced())
                        .textInputAutocapitalization(.characters)
                    TextField("Hex bytes, e.g. a5 01 00", text: $writeHex).font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                    Toggle("With response", isOn: $writeWithResponse)
                    Button("Send") { radar.write(hex: writeHex, to: writeChar, withResponse: writeWithResponse) }
                } header: {
                    Text("Write")
                } footer: {
                    Text("For replaying commands seen in a capture of the official app's traffic (e.g. a 'start streaming' command).")
                }
            }

            if model.settings.radar.enabled {
                Section("Decoded with current settings") {
                    if let last = radar.lastSpeed {
                        Text(SpeedBadge.label(speed: last.speed, unit: last.unit)).font(.title.bold())
                    } else {
                        Text("No speed decoded yet").foregroundStyle(.secondary)
                    }
                }
            }

            Section("Log") {
                ForEach(Array(radar.recent.suffix(80).reversed())) { line in
                    Text(line.text).font(.caption2.monospaced())
                }
            }
        }
        .navigationTitle("Bluetooth explorer")
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { markerFocused = false }
            }
        }
    }

    private func recentlyUpdated(_ c: RadarManager.CharacteristicInfo) -> Bool {
        guard let d = c.lastUpdate else { return false }
        return Date().timeIntervalSince(d) < 1
    }
}
