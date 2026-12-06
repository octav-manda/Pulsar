// A fake Bluetooth heart-rate strap on the Mac, for testing Pulsar's Wearable mode without a real
// strap. Advertises the standard Heart Rate service (0x180D) and sends Heart Rate Measurement
// notifications (0x2A37) with beat-to-beat RR intervals, like a Polar/Garmin strap.
// Its beats come from nowhere real, so Pulsar must REJECT a scan with it: the face pulse won't match.
//
//   ./fake-hr-strap [bpm]        (default 72; Ctrl-C to stop)
import CoreBluetooth
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
let bpm = Double(CommandLine.arguments.dropFirst().first ?? "") ?? 72

final class Strap: NSObject, CBPeripheralManagerDelegate {
    let hrService = CBUUID(string: "180D")
    let hrMeasurement = CBUUID(string: "2A37")
    var pm: CBPeripheralManager!
    var ch: CBMutableCharacteristic!
    var subscribers = 0
    var timer: DispatchSourceTimer?
    var beatNo = 0

    override init() {
        super.init()
        pm = CBPeripheralManager(delegate: self, queue: .main)
    }

    func peripheralManagerDidUpdateState(_ p: CBPeripheralManager) {
        switch p.state {
        case .poweredOn:
            ch = CBMutableCharacteristic(type: hrMeasurement, properties: [.notify], value: nil, permissions: [.readable])
            let s = CBMutableService(type: hrService, primary: true)
            s.characteristics = [ch]
            p.add(s)
        case .unauthorized: print("Bluetooth not allowed for this terminal: System Settings → Privacy & Security → Bluetooth"); exit(1)
        case .poweredOff: print("Bluetooth is off on the Mac"); exit(1)
        case .unsupported: print("This Mac can't act as a Bluetooth peripheral"); exit(1)
        default: print("Bluetooth state \(p.state.rawValue)")
        }
    }

    func peripheralManager(_ p: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error { print("add service failed: \(error)"); exit(1) }
        p.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [hrService], CBAdvertisementDataLocalNameKey: "Pulsar Test Strap"])
    }

    func peripheralManagerDidStartAdvertising(_ p: CBPeripheralManager, error: Error?) {
        if let error { print("advertising failed: \(error)"); exit(1) }
        print(String(format: "advertising as \"Pulsar Test Strap\" · %.0f bpm · waiting for the phone to connect…", bpm))
    }

    func peripheralManager(_ p: CBPeripheralManager, central: CBCentral, didSubscribeTo c: CBCharacteristic) {
        subscribers += 1
        print("phone connected and subscribed — sending heartbeats")
        if timer == nil { scheduleBeat() }
    }

    func peripheralManager(_ p: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom c: CBCharacteristic) {
        subscribers = max(0, subscribers - 1)
        print("phone unsubscribed")
    }

    /// One notification per beat: flags 0x16 = UINT8 heart rate, sensor contact supported + detected,
    /// RR intervals present; RR in 1/1024 s. A little natural-looking variability (±4 %, slow drift).
    func scheduleBeat() {
        beatNo += 1
        let drift = 1 + 0.03 * sin(Double(beatNo) / 9)
        let rr = 60 / bpm * drift * (1 + Double.random(in: -0.04...0.04))
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + rr)
        t.setEventHandler { [self] in
            let rr1024 = UInt16(min(65535, (rr * 1024).rounded()))
            let hr = UInt8(min(255, (60 / rr).rounded()))
            let packet = Data([0x16, hr, UInt8(rr1024 & 0xFF), UInt8(rr1024 >> 8)])
            if subscribers > 0 {
                let ok = pm.updateValue(packet, for: ch, onSubscribedCentrals: nil)
                if beatNo % 10 == 0 { print(String(format: "beat %d · %d bpm · RR %.0f ms%@", beatNo, hr, rr * 1000, ok ? "" : " (queue full)")) }
            }
            scheduleBeat()
        }
        timer = t
        t.resume()
    }
}

let strap = Strap()
signal(SIGINT) { _ in print("\nstopped"); exit(0) }
RunLoop.main.run()
