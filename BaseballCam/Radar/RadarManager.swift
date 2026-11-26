import CoreBluetooth
import CoreMedia
import Foundation

struct RadarInitWrite: Codable, Equatable, Identifiable {
    var id = UUID()
    var characteristicUUID: String = ""
    var hex: String = ""
    var withResponse: Bool = true
}

struct RadarSettings: Codable, Equatable {
    /// Connect to the saved radar on launch and decode speeds.
    var enabled = false
    var deviceIdentifier = ""
    var deviceName = ""
    /// Characteristic that carries the speed. Empty = try every notifying characteristic.
    var characteristicUUID = ""
    /// Bytes to write after connecting, if the radar needs a "start streaming" command
    /// (copy them from a capture of the official app's traffic).
    var initWrites: [RadarInitWrite] = []
    var decoder = RadarDecoderConfig()
    /// Burn the last speed into the (delayed) live stream.
    var showOnStream = true
    /// How long a speed stays on screen.
    var badgeSeconds: Double = 6
}

/// One line of a BLE capture log (Documents/BLE Logs/*.jsonl). Read by Tools/ble_decode.py.
struct BLELogEntry: Codable {
    var wall: String
    /// Host clock seconds (same clock as video timestamps).
    var host: Double
    /// adv | connect | disconnect | service | characteristic | read | notify | write | marker | note
    var kind: String
    var device: String?
    var service: String?
    var char: String?
    var props: String?
    var hex: String?
    /// For markers: the speed the radar's screen showed.
    var value: Double?
    var note: String?
}

/// CoreBluetooth central for the radar. Doubles as a protocol explorer:
/// subscribes to every notifying characteristic, reads every readable one, and
/// (while capturing) logs every byte with host-clock timestamps.
final class RadarManager: NSObject, ObservableObject {
    enum Status: Equatable {
        case poweredOff, unauthorized, idle, scanning, connecting(String), connected(String)

        var label: String {
            switch self {
            case .poweredOff: return "Bluetooth off"
            case .unauthorized: return "Bluetooth not allowed"
            case .idle: return "Not connected"
            case .scanning: return "Scanning…"
            case .connecting(let n): return "Connecting to \(n)…"
            case .connected(let n): return "Connected: \(n)"
            }
        }
    }

    struct Discovered: Identifiable {
        let id: UUID
        var name: String
        var rssi: Int
        var advertisement: String
        let peripheral: CBPeripheral
    }

    struct CharacteristicInfo: Identifiable {
        var id: String { uuid }
        let uuid: String
        let service: String
        let properties: String
        var lastHex = ""
        var count = 0
        var lastUpdate: Date?
    }

    struct LogLine: Identifiable {
        let id = UUID()
        let text: String
    }

    @Published private(set) var status: Status = .idle
    @Published private(set) var discovered: [Discovered] = []
    @Published private(set) var characteristics: [CharacteristicInfo] = []
    @Published private(set) var recent: [LogLine] = []
    @Published private(set) var isCapturing = false
    @Published private(set) var captureURL: URL?
    @Published private(set) var markerCount = 0
    @Published private(set) var lastSpeed: (speed: Double, unit: SpeedUnit, date: Date)?

    var settings = RadarSettings() {
        didSet {
            if settings.enabled && !oldValue.enabled { connectSaved() }
        }
    }

    /// Decoded speed: (speed, unit, host time, raw packet). Called on main.
    var onReading: ((Double, SpeedUnit, Double, Data) -> Void)?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var cbCharacteristics: [CBUUID: CBCharacteristic] = [:]
    private var capture: JSONLWriter?
    private var lastEmitted: (speed: Double, host: Double)?
    private var wantsConnection = false
    private let iso = ISO8601DateFormatter()

    static var logsFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BLE Logs", isDirectory: true)
    }

    override init() {
        super.init()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // Creating the manager shows the Bluetooth permission prompt the first time.
        central = CBCentralManager(delegate: self, queue: .main)
    }

    private var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    // MARK: - Scanning & connecting

    func startScan() {
        guard central.state == .poweredOn else { return }
        discovered = []
        // Scan everything: we don't know the radar's service UUIDs yet.
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        status = .scanning
    }

    func stopScan() {
        central.stopScan()
        if status == .scanning { status = .idle }
    }

    func connect(_ id: UUID) {
        guard let item = discovered.first(where: { $0.id == id }) else { return }
        stopScan()
        connect(item.peripheral)
    }

    private func connect(_ p: CBPeripheral) {
        peripheral = p
        p.delegate = self
        wantsConnection = true
        status = .connecting(p.name ?? "device")
        central.connect(p)
    }

    /// Reconnects to the radar saved in Settings (no scan needed).
    func connectSaved() {
        guard central.state == .poweredOn, settings.enabled, peripheral == nil,
              let uuid = UUID(uuidString: settings.deviceIdentifier),
              let p = central.retrievePeripherals(withIdentifiers: [uuid]).first else { return }
        connect(p)
    }

    func disconnect() {
        wantsConnection = false
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
    }

    var connectedPeripheral: (id: UUID, name: String)? {
        guard let p = peripheral, p.state == .connected else { return nil }
        return (p.identifier, p.name ?? "device")
    }

    // MARK: - Capture

    func startCapture() {
        try? FileManager.default.createDirectory(at: Self.logsFolder, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let url = Self.logsFolder.appendingPathComponent("ble-\(formatter.string(from: Date())).jsonl")
        capture = JSONLWriter(url: url)
        captureURL = url
        isCapturing = true
        markerCount = 0
        log(kind: "note", note: "capture started")
        // Re-log the current GATT table so the capture file stands alone.
        for c in characteristics {
            log(kind: "characteristic", service: c.service, char: c.uuid, props: c.properties, hex: c.lastHex.isEmpty ? nil : c.lastHex)
        }
    }

    func stopCapture() {
        log(kind: "note", note: "capture stopped")
        capture?.close()
        capture = nil
        isCapturing = false
    }

    /// "The radar's screen shows X right now." The decoder script lines these up with the packets.
    func addMarker(speed: Double) {
        log(kind: "marker", value: speed, note: "display showed \(speed)")
        markerCount += 1
    }

    func addNote(_ text: String) {
        log(kind: "note", note: text)
    }

    // MARK: - Writing

    func write(hex: String, to characteristicUUID: String, withResponse: Bool) {
        guard let p = peripheral, let c = cbCharacteristics[CBUUID(string: characteristicUUID)] else {
            appendRecent("write failed: characteristic \(characteristicUUID) not found")
            return
        }
        let data = Data(RadarDecoderConfig.bytes(fromHex: hex))
        p.writeValue(data, for: c, type: withResponse ? .withResponse : .withoutResponse)
        log(kind: "write", service: c.service?.uuid.uuidString, char: c.uuid.uuidString, hex: data.hexString)
    }

    // MARK: - Logging

    private func log(kind: String, device: String? = nil, service: String? = nil, char: String? = nil,
                     props: String? = nil, hex: String? = nil, value: Double? = nil, note: String? = nil) {
        let entry = BLELogEntry(wall: iso.string(from: Date()), host: now, kind: kind, device: device,
                                service: service, char: char, props: props, hex: hex, value: value, note: note)
        capture?.write(entry)
        if kind != "adv" {
            var text = kind
            if let char { text += " \(char.prefix(8))" }
            if let hex { text += " \(hex)" }
            if let value { text += " = \(value)" }
            if let note, kind != "marker" { text += " \(note)" }
            appendRecent(text)
        }
    }

    private func appendRecent(_ text: String) {
        recent.append(LogLine(text: text))
        if recent.count > 300 { recent.removeFirst(recent.count - 300) }
    }

    // MARK: - Decoding

    private func handleValue(_ data: Data, characteristic: CBCharacteristic) {
        let uuid = characteristic.uuid.uuidString
        if let i = characteristics.firstIndex(where: { $0.uuid == uuid }) {
            characteristics[i].lastHex = data.hexString
            characteristics[i].count += 1
            characteristics[i].lastUpdate = Date()
        }
        log(kind: "notify", service: characteristic.service?.uuid.uuidString, char: uuid, hex: data.hexString)

        guard settings.enabled else { return }
        if !settings.characteristicUUID.isEmpty,
           CBUUID(string: settings.characteristicUUID) != characteristic.uuid { return }
        guard let speed = settings.decoder.decode(data) else { return }

        // Radars often repeat the same reading in several packets: only emit new pitches.
        let host = now
        if let last = lastEmitted, abs(last.speed - speed) < 0.05, host - last.host < 2 { return }
        lastEmitted = (speed, host)
        lastSpeed = (speed, settings.decoder.unit, Date())
        onReading?(speed, settings.decoder.unit, host, data)
    }

    private static func describe(_ p: CBCharacteristicProperties) -> String {
        var parts: [String] = []
        if p.contains(.read) { parts.append("read") }
        if p.contains(.write) { parts.append("write") }
        if p.contains(.writeWithoutResponse) { parts.append("writeNoResp") }
        if p.contains(.notify) { parts.append("notify") }
        if p.contains(.indicate) { parts.append("indicate") }
        return parts.joined(separator: ",")
    }
}

extension RadarManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            status = .idle
            connectSaved()
        case .unauthorized: status = .unauthorized
        default: status = .poweredOff
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? "Unnamed"
        var adv: [String] = []
        if let m = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data { adv.append("mfr \(m.hexString)") }
        if let s = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] {
            adv.append("svc " + s.map(\.uuidString).joined(separator: ","))
        }
        if let sd = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] {
            adv.append(contentsOf: sd.map { "data \($0.key.uuidString)=\($0.value.hexString)" })
        }
        let advText = adv.joined(separator: " ")

        if let i = discovered.firstIndex(where: { $0.id == peripheral.identifier }) {
            // Some devices broadcast measurements in their advertisements: log changes.
            if discovered[i].advertisement != advText {
                log(kind: "adv", device: peripheral.identifier.uuidString, hex: advText, note: name)
            }
            discovered[i].rssi = RSSI.intValue
            discovered[i].advertisement = advText
            discovered[i].name = name
        } else {
            discovered.append(Discovered(id: peripheral.identifier, name: name, rssi: RSSI.intValue,
                                         advertisement: advText, peripheral: peripheral))
            log(kind: "adv", device: peripheral.identifier.uuidString, hex: advText, note: name)
        }
        // Likely radars first, then by signal strength.
        discovered.sort { a, b in
            let ar = Self.looksLikeRadar(a.name), br = Self.looksLikeRadar(b.name)
            return ar != br ? ar : a.rssi > b.rssi
        }
    }

    static func looksLikeRadar(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.contains("pocket") || n.contains("radar") || n.contains("coach") || n.hasPrefix("pr")
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        status = .connected(peripheral.name ?? "device")
        characteristics = []
        cbCharacteristics = [:]
        log(kind: "connect", device: peripheral.identifier.uuidString, note: peripheral.name)
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        log(kind: "disconnect", device: peripheral.identifier.uuidString, note: "connect failed: \(error?.localizedDescription ?? "")")
        status = .idle
        self.peripheral = nil
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        log(kind: "disconnect", device: peripheral.identifier.uuidString, note: error?.localizedDescription)
        status = .idle
        if wantsConnection {
            // Pending connect: iOS reconnects as soon as the radar is back in range / switched on.
            status = .connecting(peripheral.name ?? "device")
            central.connect(peripheral)
        } else {
            self.peripheral = nil
        }
    }
}

extension RadarManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        for service in peripheral.services ?? [] {
            log(kind: "service", service: service.uuid.uuidString)
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] {
            cbCharacteristics[c.uuid] = c
            let props = Self.describe(c.properties)
            characteristics.append(CharacteristicInfo(uuid: c.uuid.uuidString, service: service.uuid.uuidString, properties: props))
            log(kind: "characteristic", service: service.uuid.uuidString, char: c.uuid.uuidString, props: props)
            if c.properties.contains(.notify) || c.properties.contains(.indicate) {
                peripheral.setNotifyValue(true, for: c)
            }
            if c.properties.contains(.read) {
                peripheral.readValue(for: c)
            }
        }
        // Send the configured start-up commands once their characteristics exist.
        for w in settings.initWrites where !w.hex.isEmpty {
            if service.characteristics?.contains(where: { $0.uuid == CBUUID(string: w.characteristicUUID) }) == true {
                write(hex: w.hex, to: w.characteristicUUID, withResponse: w.withResponse)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            log(kind: "note", char: characteristic.uuid.uuidString, note: "read error: \(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value else { return }
        handleValue(data, characteristic: characteristic)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            // "Encryption is insufficient" = the radar wants to pair. iOS shows the pairing prompt;
            // enter the 3-digit code shown on the radar.
            log(kind: "note", char: characteristic.uuid.uuidString, note: "subscribe error: \(error.localizedDescription)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error { log(kind: "note", char: characteristic.uuid.uuidString, note: "write error: \(error.localizedDescription)") }
    }
}
