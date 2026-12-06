# Pulsar

**Human verification with your heartbeat.** Pulsar checks that a live person is in front of the phone by measuring the *same heart* in two places at once and confirming they match: the pulse seen in the face (front camera, rPPG) and a second signal (finger on the rear camera + flash, chest via microphone/accelerometer, or a Bluetooth heart-rate strap). Random challenges during the scan (flash cut-offs, colored screen flashes) make replayed or synthetic video fail. A passing scan issues a short-lived signed "I'm human" token that a website can verify through a QR code.

Built at **Hackathon 2080** (December 2026) by team **3z3n**.

## Repository layout

| Folder | What's inside |
|---|---|
| `ios/` | iOS app (SwiftUI). `Pulsar/` is the app, `PulseCore/` is a Swift package with all the signal processing and decision logic (DSP, face signal, beat timing, human proof, token) plus unit tests. |
| `web/` | Demo website that shows a QR challenge and verifies the phone's token. `src/page.html` is the source, `build.py` produces the self-contained `pulsar-demo.html`. |
| `tools/fake-hr-strap/` | macOS command-line tool that pretends to be a Bluetooth heart-rate strap, used to check that Pulsar **rejects** a heartbeat that doesn't belong to the face. |
| `docs/ANALYSIS.md` | Technical notes on the algorithm, the bugs found and the fixes in the iOS port (Romanian, with an English summary). |

## Running

### iOS app
Requires Xcode 15+ and a physical iPhone (camera, flash and sensors are needed).

```bash
open ios/Pulsar.xcodeproj
```
Set your own signing team in *Signing & Capabilities*, then run on the device. The project is generated with [XcodeGen](https://github.com/yonaskolb/XcodeGen) from `ios/project.yml` (`cd ios && xcodegen`) if you prefer regenerating it.

### Core library tests
```bash
cd ios/PulseCore
swift test
```
`ReplayTests` re-analyses recorded scan sessions and is skipped unless `PULSAR_SESSIONS` points at a folder of session `.json` files.

### Web demo
Open `web/pulsar-demo.html` in a browser (camera access is needed for the QR scan). To rebuild it after editing `web/src/page.html` or `web/trusted.json`:
```bash
python3 web/build.py
```

### Fake heart-rate strap (macOS)
```bash
cd tools/fake-hr-strap
swiftc main.swift -o fake-hr-strap -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist
./fake-hr-strap 72
```

## Third-party code
`web/vendor/` contains `qrcode.js` and `jsQR.js`; their licenses are in `web/vendor/LICENSES.txt`.
