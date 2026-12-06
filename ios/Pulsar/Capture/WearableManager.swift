import CoreBluetooth
import Foundation
import PulseCore
import QuartzCore

/// Bluetooth LE heart-rate wearables: anything exposing the standard Heart Rate service (0x180D),
/// e.g. Polar H10/H9/Verity Sense, Garmin HRM, Wahoo TICKR, Coospo/Magene straps, or watches in
/// "broadcast heart rate" mode. RR intervals (beat-to-beat) are required for the full check.
final class WearableManager: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    struct Device: Identifiable, Equatable {
        let id: UUID
        var name: String
        var rssi: Int
    }

    static let hrService = CBUUID(string: "180D")
    static let hrMeasurement = CBUUID(string: "2A37")

    @Published private(set) var status = "Starting Bluetooth…"
    @Published private(set) var devices: [Device] = []
    @Published private(set) var connectedName: String?
    @Published private(set) var lastBPM: Int?
    @Published private(set) var hasRR = false
    @Published private(set) var contact: Bool?

    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var peripheral: CBPeripheral?
    private let queue = DispatchQueue(label: "pulsar.ble", qos: .userInitiated)
    private let lock = NSLock()
    private var clock = BeatClock()
    private var wantScan = false

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: queue)
    }

    // MARK: - Public API (any thread)

    func startScan() {
        queue.async { [self] in
            wantScan = true
            guard central.state == .poweredOn else { return }
            // Straps already connected to the phone (e.g. by another app) do not advertise.
            for p in central.retrieveConnectedPeripherals(withServices: [Self.hrService]) {
                remember(p, rssi: 0)
            }
            central.scanForPeripherals(withServices: [Self.hrService], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            publish { self.status = "Looking for heart rate sensors…" }
        }
    }

    func stopScan() {
        queue.async { [self] in wantScan = false; if central.state == .poweredOn { central.stopScan() } }
    }

    func connect(_ id: UUID) {
        queue.async { [self] in
            guard let p = peripherals[id] else { return }
            if let old = peripheral, old.identifier != id {
                old.delegate = nil
                central.cancelPeripheralConnection(old)
                // Beats from two devices must never be mixed into one timeline.
                lock.withLock { clock.reset() }
                publish { self.lastBPM = nil; self.hasRR = false; self.contact = nil }
            }
            peripheral = p
            p.delegate = self
            central.stopScan()
            central.connect(p)
            publish { self.status = "Connecting to \(p.name ?? "sensor")…" }
        }
    }

    func disconnect() {
        queue.async { [self] in
            if let p = peripheral { central.cancelPeripheralConnection(p) }
            peripheral = nil
            lock.withLock { clock.reset() }
            publish { self.connectedName = nil; self.lastBPM = nil; self.hasRR = false }
        }
    }

    /// Restarts beat collection (call when a measurement starts).
    func resetBeats() { lock.withLock { clock.reset() } }

    func snapshot() -> BeatClock { lock.withLock { clock } }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        switch c.state {
        case .poweredOn:
            publish { self.status = "Bluetooth is on" }
            if wantScan { startScan() }
        case .poweredOff: publish { self.status = "Bluetooth is off. Turn it on in Control Center." }
        case .unauthorized: publish { self.status = "Pulsar can't use Bluetooth. Allow it in Settings → Pulsar." }
        case .unsupported: publish { self.status = "Bluetooth isn't available on this device." }
        default: break
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? p.name
        remember(p, rssi: rssi.intValue, name: name)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        Log.info("ble: connected to \(p.name ?? p.identifier.uuidString)")
        publish { self.connectedName = p.name ?? "Heart rate sensor"; self.status = "Connected. Waiting for heartbeats…" }
        p.discoverServices([Self.hrService])
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        Log.error("ble: connect to \(p.name ?? p.identifier.uuidString) failed: \(error.map { "\($0)" } ?? "no error")")
        publish { self.status = "Couldn't connect. Make sure the sensor is on and nearby." }
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard p.identifier == peripheral?.identifier else { return }
        lock.withLock { clock.reset() }
        Log.error("ble: \(p.name ?? p.identifier.uuidString) disconnected: \(error.map { "\($0)" } ?? "by request")")
        publish { self.connectedName = nil; self.lastBPM = nil; self.hasRR = false; self.contact = nil; self.status = "The sensor disconnected." }
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        if let error { Log.error("ble: service discovery failed: \(error)") }
        for s in p.services ?? [] where s.uuid == Self.hrService {
            p.discoverCharacteristics([Self.hrMeasurement], for: s)
        }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        if let error { Log.error("ble: characteristic discovery failed: \(error)") }
        for ch in s.characteristics ?? [] where ch.uuid == Self.hrMeasurement {
            p.setNotifyValue(true, for: ch)
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        let arrival = CACurrentMediaTime() // stamp first: the beat clock relies on the least-delayed arrival
        if let error { Log.error("ble: notification error: \(error)"); return }
        // Late notifications from a previously selected device are ignored.
        guard p.identifier == peripheral?.identifier else { return }
        guard ch.uuid == Self.hrMeasurement, let data = ch.value,
              let m = HeartRateMeasurement.parse([UInt8](data)) else { return }
        let (hasRR, bpm) = lock.withLock { () -> (Bool, Int?) in
            clock.add(m, arrival: arrival)
            return (clock.hasRR, clock.lastBPM)
        }
        publish {
            self.lastBPM = bpm
            self.contact = m.sensorContact
            self.hasRR = hasRR
            self.status = hasRR ? "Receiving heartbeats" : "Receiving heart rate only. This sensor doesn't send beat-to-beat data."
        }
    }

    // MARK: - Helpers

    private func remember(_ p: CBPeripheral, rssi: Int, name: String? = nil) {
        peripherals[p.identifier] = p
        let d = Device(id: p.identifier, name: name ?? p.name ?? "Heart rate sensor", rssi: rssi)
        publish {
            if let i = self.devices.firstIndex(where: { $0.id == d.id }) { self.devices[i] = d } else { self.devices.append(d) }
            self.devices.sort { $0.rssi > $1.rssi }
        }
    }

    private func publish(_ f: @escaping () -> Void) { DispatchQueue.main.async(execute: f) }
}
