import CoreBluetooth
import CoreMedia
import Foundation
import UIKit

struct RadarInitWrite: Codable, Equatable, Identifiable {
    var id = UUID()
    var characteristicUUID: String = ""
    var hex: String = ""
    var withResponse: Bool = true
}

enum RadarKind: String, Codable, CaseIterable, Identifiable {
    /// Pocket Radar Smart Coach: built-in login handshake and speed format, nothing to set up.
    case smartCoach
    /// Any other Bluetooth radar: speed format found with the explorer and Tools/ble_decode.py.
    case generic

    var id: String { rawValue }
    var label: String { self == .smartCoach ? "Pocket Radar Smart Coach" : "Other (custom decoder)" }
}

struct RadarSettings: Codable, Equatable {
    /// Connect to the saved radar on launch and decode speeds.
    var enabled = false
    var kind: RadarKind = .smartCoach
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
    /// Burn the last speed into the recorded video files too.
    var showInRecording = true
    /// How long a speed stays on screen.
    var badgeSeconds: Double = 6
    /// Seconds from the radar reading (the ball is still in the air) to the speed appearing.
    var speedDelay: Double = 1.0
    /// Seconds from the speed appearing to the new count appearing (with a live score).
    var countDelay: Double = 1.5

    var timingConfig: PitchTiming.Config {
        var c = PitchTiming.Config()
        c.speedDelay = speedDelay
        c.countDelay = countDelay
        return c
    }

    init() {}

    /// Tolerant decoding, so a new field doesn't reset the saved radar.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            ((try? c.decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
        }
        let d = RadarSettings()
        enabled = value(.enabled, d.enabled)
        kind = value(.kind, d.kind)
        deviceIdentifier = value(.deviceIdentifier, d.deviceIdentifier)
        deviceName = value(.deviceName, d.deviceName)
        characteristicUUID = value(.characteristicUUID, d.characteristicUUID)
        initWrites = value(.initWrites, d.initWrites)
        self.decoder = value(.decoder, d.decoder)
        showOnStream = value(.showOnStream, d.showOnStream)
        showInRecording = value(.showInRecording, d.showInRecording)
        badgeSeconds = value(.badgeSeconds, d.badgeSeconds)
        speedDelay = value(.speedDelay, d.speedDelay)
        countDelay = value(.countDelay, d.countDelay)
    }
}

/// One line of a BLE capture log (Documents/BLE Logs/*.jsonl). Read by Tools/ble_decode.py.
struct BLELogEntry: Codable {
    var wall: String
    /// Host clock seconds (same clock as video timestamps).
    var host: Double
    /// adv | connect | disconnect | service | characteristic | read | notify | write | decrypted | marker | note
    /// (decrypted: a Smart Coach message after decryption)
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
        case poweredOff, unauthorized, idle, scanning, searching(String), connecting(String), loggingIn(String), connected(String)

        var label: String {
            switch self {
            case .poweredOff: return "Bluetooth off"
            case .unauthorized: return "Bluetooth not allowed"
            case .idle: return "Not connected"
            case .scanning: return "Scanning…"
            case .searching(let n): return "Looking for \(n)… (is it switched on?)"
            case .connecting(let n): return "Connecting to \(n)…"
            case .loggingIn(let n): return "Logging in to \(n)…"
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
        /// Set for a Pocket Radar Smart Coach.
        var smartCoach: SmartCoach.Advertisement?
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
    /// Smart Coach status, e.g. "Battery 80% · measuring".
    @Published private(set) var detail = ""
    /// Smart Coach battery level (percent), once it has reported one.
    @Published private(set) var battery: Int?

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
    /// Smart Coach login for the current connection (nil for other radars).
    private var session: SmartCoachSession?
    /// Latest Smart Coach advertisement per device: it carries the login password.
    private var smartCoachAds: [UUID: SmartCoach.Advertisement] = [:]
    /// Scanning in the background for this radar, to reconnect when it's seen.
    private var searchingFor: UUID?
    /// Connect to the saved Smart Coach even while it says "in use by another phone". That flag is usually
    /// this phone's own old connection (the app was closed without logging out), and the radar keeps it set
    /// until someone connects. Cleared after a failed attempt, so a radar that really is in use elsewhere
    /// isn't hammered; set again after a good login.
    private var ignoreInUse = true
    private var heartbeat: Timer?
    private var loginTimeout: DispatchWorkItem?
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
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(didEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(willEnterForeground), name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    /// Let go of the radar when the app leaves the screen. iOS pauses the app (so the heartbeat stops) but can
    /// keep the Bluetooth link open, and if the app is then swiped away the radar still thinks a phone has it.
    /// Closing the link cleanly frees it at once. The Smart Coach has no log-out message; this is its log-out.
    @objc private func didEnterBackground() {
        guard peripheral != nil || searchingFor != nil else { return }
        log(kind: "note", note: "app in background: disconnecting from the radar")
        disconnect()
        central.stopScan()
        peripheral = nil
        status = .idle
    }

    @objc private func willEnterForeground() {
        connectSaved()
    }

    private var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    // MARK: - Scanning & connecting

    func startScan() {
        guard central.state == .poweredOn else { return }
        discovered = []
        searchingFor = nil
        // Scan everything: we don't know the radar's service UUIDs yet.
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        status = .scanning
    }

    func stopScan() {
        central.stopScan()
        searchingFor = nil
        if status == .scanning { status = .idle }
        if case .searching = status { status = .idle }
    }

    /// Scans until `id` advertises, then connects. A Smart Coach needs this: its login password is in the
    /// advertisement, so it can't be reconnected from the saved identifier alone.
    private func search(for id: UUID, name: String) {
        guard central.state == .poweredOn else { return }
        searchingFor = id
        status = .searching(name)
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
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
        session = nil
        if settings.kind == .smartCoach, let ad = smartCoachAds[p.identifier] {
            session = SmartCoachSession(password: ad.password)
            if !ad.available {
                appendRecent("note: the radar says another phone is connected. Close the Pocket Radar app")
            }
        }
        status = .connecting(p.name ?? "device")
        central.connect(p)
    }

    /// Reconnects to the radar saved in Settings.
    func connectSaved() {
        guard central.state == .poweredOn, settings.enabled, peripheral == nil,
              let uuid = UUID(uuidString: settings.deviceIdentifier) else { return }
        ignoreInUse = true
        let name = settings.deviceName.isEmpty ? "radar" : settings.deviceName
        if settings.kind == .smartCoach {
            search(for: uuid, name: name)
        } else if let p = central.retrievePeripherals(withIdentifiers: [uuid]).first {
            connect(p)
        }
    }

    func disconnect() {
        wantsConnection = false
        searchingFor = nil
        endSession()
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
    }

    /// Asks a connected Smart Coach to start or stop measuring (like its trigger button).
    func setMeasuring(_ on: Bool) {
        guard let s = session, s.authenticated,
              let m = s.encrypt(on ? SmartCoach.radarOn : SmartCoach.radarOff) else { return }
        writeCommand(m, note: on ? "radar on" : "radar off")
    }

    var isSmartCoachSession: Bool { session?.authenticated == true }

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

    private func writeCommand(_ bytes: [UInt8], note: String? = nil) {
        guard let p = peripheral, let c = cbCharacteristics[CBUUID(string: SmartCoach.commandUUID)] else {
            appendRecent("write failed: Smart Coach command characteristic not found")
            return
        }
        p.writeValue(Data(bytes), for: c, type: .withResponse)
        log(kind: "write", service: SmartCoach.serviceUUID, char: SmartCoach.commandUUID, hex: Data(bytes).hexString, note: note)
    }

    // MARK: - Smart Coach login

    private func beginLogin() {
        guard let s = session, !s.authenticated else { return }
        writeCommand(s.start, note: "login: password from advertisement")
        loginTimeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let s = self.session, !s.authenticated else { return }
            self.log(kind: "note", note: "login timed out: no key exchange from the radar")
            self.detail = "The radar didn't answer the login. Switch it off and on, and close the Pocket Radar app."
            if let p = self.peripheral { self.central.cancelPeripheralConnection(p) } // reconnects with a fresh scan
        }
        loginTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }

    private func handleSmartCoach(_ data: Data) {
        guard var s = session else { return }
        let events = s.handle([UInt8](data))
        session = s
        var lastMessage = data
        for e in events {
            switch e {
            case .write(let bytes):
                writeCommand(bytes)
            case .authenticated(let keyCheckPassed):
                loginTimeout?.cancel()
                ignoreInUse = true
                log(kind: "note", note: keyCheckPassed ? "logged in" : "logged in, but the key check failed: speeds may be garbled")
                status = .connected(peripheral?.name ?? "radar")
                detail = "Logged in"
                startHeartbeat()
            case .wrongPassword:
                loginTimeout?.cancel()
                log(kind: "note", note: "the radar rejected the login password")
                detail = "The radar rejected the login. Switch it off and on, then try again."
                if let p = peripheral { central.cancelPeripheralConnection(p) }
            case .decrypted(let m):
                lastMessage = Data(m)
                log(kind: "decrypted", service: SmartCoach.serviceUUID, char: SmartCoach.notifyUUID, hex: lastMessage.hexString)
            case .status(let measuring, let battery, let usb):
                self.battery = battery
                var parts = ["Battery \(battery)%"]
                if usb { parts.append("USB power") }
                if let measuring { parts.append(measuring ? "measuring" : "idle") }
                detail = parts.joined(separator: " · ")
            case .speed(let speed, let unit):
                emit(speed: Double(speed), unit: unit, raw: lastMessage)
            }
        }
    }

    private func startHeartbeat() {
        heartbeat?.invalidate()
        // The radar drops the link without a regular status request.
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, let beat = self.session?.heartbeat else { return }
            guard let p = self.peripheral, let c = self.cbCharacteristics[CBUUID(string: SmartCoach.commandUUID)] else { return }
            p.writeValue(Data(beat), for: c, type: .withResponse) // not logged: once a second
        }
    }

    private func endSession() {
        battery = nil
        heartbeat?.invalidate()
        heartbeat = nil
        loginTimeout?.cancel()
        loginTimeout = nil
        session = nil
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

        if session != nil {
            if characteristic.uuid == CBUUID(string: SmartCoach.notifyUUID) { handleSmartCoach(data) }
            return
        }

        if !settings.characteristicUUID.isEmpty,
           CBUUID(string: settings.characteristicUUID) != characteristic.uuid { return }
        guard let speed = settings.decoder.decode(data) else { return }
        emit(speed: speed, unit: settings.decoder.unit, raw: data)
    }

    private func emit(speed: Double, unit: SpeedUnit, raw: Data) {
        // Radars often repeat the same reading in several packets: only emit new pitches.
        let host = now
        if let last = lastEmitted, abs(last.speed - speed) < 0.05, host - last.host < 2 { return }
        lastEmitted = (speed, host)
        lastSpeed = (speed, unit, Date())
        guard settings.enabled else { return }
        onReading?(speed, unit, host, raw)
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
        let smartCoach = (advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data)
            .flatMap(SmartCoach.advertisement(fromManufacturerData:))
        if let smartCoach { smartCoachAds[peripheral.identifier] = smartCoach }

        if let target = searchingFor {
            // Background search for the saved radar: connect once it can take a connection.
            guard peripheral.identifier == target else { return }
            if settings.kind == .smartCoach {
                guard let smartCoach else { return }
                if !smartCoach.available {
                    guard ignoreInUse else {
                        detail = "The radar says another phone is connected. Close the Pocket Radar app there, or switch the radar off and on."
                        return
                    }
                    ignoreInUse = false // one try; wait for it to be free after that
                    log(kind: "note", note: "radar says it's in use: trying anyway (probably this phone's old connection)")
                }
            }
            central.stopScan()
            searchingFor = nil
            connect(peripheral)
            return
        }

        if let i = discovered.firstIndex(where: { $0.id == peripheral.identifier }) {
            // Some devices broadcast measurements in their advertisements: log changes.
            if discovered[i].advertisement != advText {
                log(kind: "adv", device: peripheral.identifier.uuidString, hex: advText, note: name)
            }
            discovered[i].rssi = RSSI.intValue
            discovered[i].advertisement = advText
            discovered[i].name = name
            discovered[i].smartCoach = smartCoach ?? discovered[i].smartCoach
        } else {
            discovered.append(Discovered(id: peripheral.identifier, name: name, rssi: RSSI.intValue,
                                         advertisement: advText, peripheral: peripheral, smartCoach: smartCoach))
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
        return SmartCoach.looksLikeSmartCoach(name: name)
            || n.contains("pocket") || n.contains("radar") || n.contains("coach") || n.hasPrefix("pr")
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        status = session != nil ? .loggingIn(peripheral.name ?? "radar") : .connected(peripheral.name ?? "device")
        detail = ""
        characteristics = []
        cbCharacteristics = [:]
        log(kind: "connect", device: peripheral.identifier.uuidString, note: peripheral.name)
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        log(kind: "disconnect", device: peripheral.identifier.uuidString, note: "connect failed: \(error?.localizedDescription ?? "")")
        status = .idle
        let wasSmartCoach = session != nil
        endSession()
        self.peripheral = nil
        if wantsConnection, wasSmartCoach {
            search(for: peripheral.identifier, name: peripheral.name ?? "radar")
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        log(kind: "disconnect", device: peripheral.identifier.uuidString, note: error?.localizedDescription)
        // Late news of the background disconnect: a new search may already be running.
        if !wantsConnection, searchingFor != nil { return }
        status = .idle
        let wasSmartCoach = session != nil
        endSession()
        if wantsConnection, wasSmartCoach {
            // The login password comes from the advertisement, so look for the radar again first.
            self.peripheral = nil
            search(for: peripheral.identifier, name: peripheral.name ?? "radar")
        } else if wantsConnection {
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
            if session != nil {
                // Smart Coach: only the login channel. Reading or subscribing to anything else before the
                // login can make iOS show a pairing prompt the radar doesn't use.
                if c.uuid == CBUUID(string: SmartCoach.notifyUUID) { peripheral.setNotifyValue(true, for: c) }
                continue
            }
            if c.properties.contains(.notify) || c.properties.contains(.indicate) {
                peripheral.setNotifyValue(true, for: c)
            }
            if c.properties.contains(.read) {
                peripheral.readValue(for: c)
            }
        }
        // Send the configured start-up commands once their characteristics exist (other radars).
        for w in settings.initWrites where !w.hex.isEmpty && session == nil {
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
            // "Encryption is insufficient" means the device wants iOS pairing. The Smart Coach doesn't: it
            // uses the app-level login above.
            log(kind: "note", char: characteristic.uuid.uuidString, note: "subscribe error: \(error.localizedDescription)")
            return
        }
        if session != nil, characteristic.uuid == CBUUID(string: SmartCoach.notifyUUID), characteristic.isNotifying {
            // Give the radar a moment after enabling notifications (the official app waits too).
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.beginLogin() }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error { log(kind: "note", char: characteristic.uuid.uuidString, note: "write error: \(error.localizedDescription)") }
    }
}
