import AVFoundation
import PulseCore
import QuartzCore
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    enum Phase: Equatable { case home, qrScan, wearableSetup, starting, placing, measuring, analyzing, result, failed }

    struct Live: Equatable {
        var faceOK = false
        var secondOK = false
        var faceHR: Int?
        var secondHR: Int?
        var faceWave: [Double] = []
        var secondWave: [Double] = []
    }

    @Published var phase: Phase = .home
    @Published var mode: SecondMode = .finger
    @Published var live = Live()
    @Published var prompt = ""
    @Published var tip = ""
    @Published var secondsLeft = 0
    @Published var reportDate = Date()
    @Published var progress = 0.0
    @Published var flashColor: Color?
    @Published var report: AnalysisReport?
    @Published var token: String?
    /// A website waiting for this scan (read from its QR code), and the signed answer for it.
    @Published var webChallenge: WebChallenge?
    @Published var proof: String?
    @Published var failMessage = ""
    @Published private(set) var camera: CaptureEngine?
    @Published private(set) var wearable: WearableManager?

    let store = SampleStore()
    // 25 s (user's compromise). Replaying 25 real scans + 700 impostor pairs: 30 s → 1 impostor, 25 s → 3,
    // 20 s → 8, 15 s → 16, with the same genuine pass rate; shorter lets unrelated hearts look in step.
    let measureDuration = 25.0
    var thresholds: Thresholds { .forMode(mode) }

    private enum Planned { case torch, flash(FlashColor), code(ChestDSP.SoundCode) }
    private var chest: ChestSensor?
    private var timer: Timer?
    private var tick = 0
    private var placedSince: Double?
    private var measureStart = 0.0
    private var planned: [(t: Double, kind: Planned)] = []
    private var fired = 0
    private var events: [ChallengeEvent] = []
    private var playedCodes: [(t: Double, code: ChestDSP.SoundCode)] = []
    private var chestLive: [RGBSample] = []
    private var chestLiveBusy = false
    private var liveSecondSNR: Double?
    private var savedBrightness: CGFloat?
    private var faceLostSince: Double?
    private var beginPending = false
    private var flowGeneration = 0
    private var secondLostSince: Double?

    var secondName: String { mode == .wearable ? "Sensor" : mode.shortName }

    // MARK: - Website verification (QR in, signed QR out)

    func startQRScan() {
        guard phase == .home || phase == .result else { return }
        report = nil; token = nil; proof = nil
        phase = .qrScan
    }

    func cancelQRScan() { phase = .home }

    /// Returns false if the text isn't a Pulsar website code.
    func didScanQR(_ text: String) -> Bool {
        guard let c = WebChallenge.parse(text) else {
            Log.info("qr: ignored a non-Pulsar code (\(text.prefix(40)))")
            return false
        }
        webChallenge = c
        proof = nil; report = nil; token = nil
        Log.info("web challenge from \(c.site) · nonce \(c.nonce.prefix(6))… · key \(DeviceKey.shared.kind) \(DeviceKey.shared.fingerprint)")
        phase = .home
        return true
    }

    /// pulsar://v?n=…&s=… opened from the iPhone's own Camera app.
    func handleURL(_ url: URL) {
        guard [.home, .result, .failed, .qrScan].contains(phase) else { return }
        _ = didScanQR(url.absoluteString)
    }

    func clearChallenge() {
        webChallenge = nil
        proof = nil
    }

    // MARK: - Flow

    func choose(_ m: SecondMode) {
        mode = m
        if m == .wearable {
            if wearable == nil { wearable = WearableManager() }
            wearable?.startScan()
            phase = .wearableSetup
        } else {
            begin()
        }
    }

    func begin() {
        guard !beginPending, ![.starting, .placing, .measuring, .analyzing].contains(phase) else { return }
        beginPending = true
        let gen = flowGeneration
        Task {
            defer { beginPending = false }
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                fail("Pulsar needs the camera to read your pulse. Allow access in Settings → Pulsar.")
                return
            }
            if mode == .chest {
                let ok = await withCheckedContinuation { c in AVAudioApplication.requestRecordPermission { c.resume(returning: $0) } }
                guard ok else { fail("Chest mode needs the microphone to hear your heartbeat. Allow access in Settings → Pulsar."); return }
            }
            // The user may have left (back / background) while a permission prompt was up.
            guard gen == flowGeneration else { return }
            startCapture()
        }
    }

    private func startCapture() {
        wearable?.stopScan()
        store.reset()
        events = []; playedCodes = []; chestLive = []
        placedSince = nil; liveSecondSNR = nil; progress = 0; live = Live()
        setBright(true)
        phase = .starting
        prompt = "Starting cameras…"
        tip = ""
        secondsLeft = 0
        faceLostSince = nil
        secondLostSince = nil
        let cam = CaptureEngine(store: store, frontOnly: mode != .finger)
        cam.onError = { [weak self] msg in self?.fail(msg) }
        cam.onReady = { [weak self] in self?.cameraReady() }
        camera = cam
        cam.start()
    }

    private func cameraReady() {
        guard phase == .starting, let cam = camera else { return }
        switch mode {
        case .finger:
            Log.info("scan start · mode finger · back camera: \(cam.backInfo) · timestamps: sensor presentation times (host clock)")
        case .chest:
            let cs = ChestSensor()
            if let err = cs.start() { fail(err); return }
            chest = cs
            Log.info("scan start · mode chest · microphone: \(cs.sourceName) · timestamps: camera + audio on the same host clock, audio latency corrected")
        case .wearable:
            wearable?.resetBeats()
            Log.info("scan start · mode wearable · device: \(wearable?.connectedName ?? "—") · timestamps: beats rebuilt from RR intervals, anchored to the earliest arrival")
        }
        phase = .placing
        updatePlacingHint(faceOK: false, secondOK: false, secondGood: false)
        timer?.invalidate()
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.onTick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func onTick() {
        guard let cam = camera, phase == .placing || phase == .measuring else { return }
        tick += 1
        let now = CACurrentMediaTime()
        let faceOK = now - store.lastFaceTime < 0.4
        let secondOK: Bool
        switch mode {
        case .finger: secondOK = now - store.lastFingerTime < 0.4 && store.lastFingerCovered
        case .chest: secondOK = chest?.isRunning ?? false
        case .wearable:
            let c = wearable?.snapshot()
            secondOK = (c?.hasRR ?? false) && (c?.lastArrival.map { now - $0 < 2.5 } ?? false)
        }

        if mode == .chest, tick % 8 == 0, !chestLiveBusy, let cs = chest {
            chestLiveBusy = true
            Task.detached(priority: .userInitiated) {
                let s = cs.chestSamples(seconds: 7)
                await MainActor.run { self.chestLive = s; self.chestLiveBusy = false }
            }
        }

        if tick % 4 == 0 {
            let snap = store.snapshot()
            let second: SecondInput
            switch mode {
            case .finger: second = .samples(snap.finger)
            case .chest: second = .samples(chestLive)
            case .wearable: second = .beats(wearable?.snapshot().beats ?? [])
            }
            let w = PulseAnalyzer.liveWaves(face: snap.face, second: second, now: now - (mode == .chest ? 0.6 : 0),
                                            seconds: 6, mode: mode, faceRegions: snap.alignedRegions)
            liveSecondSNR = secondOK ? w.secondSNR : nil
            var l = Live()
            l.faceOK = faceOK
            l.secondOK = secondOK
            l.faceHR = faceOK ? w.faceHR.map { Int($0) } : nil
            l.secondHR = secondOK ? w.secondHR.map { Int($0) } : nil
            l.faceWave = w.face
            l.secondWave = w.second
            live = l
        }

        switch phase {
        case .placing:
            let secondGood = secondOK && (mode == .wearable || (liveSecondSNR ?? -99) >= thresholds.liveMinSecondSNR)
            if tick % 10 == 0 { updatePlacingHint(faceOK: faceOK, secondOK: secondOK, secondGood: secondGood) }
            if faceOK && secondGood {
                let since = placedSince ?? now
                placedSince = since
                let held = now - since
                progress = min(1, held / 2.5)
                if held >= 2 { cam.lockExposure(true) }
                if held >= 2.5 { startMeasuring(now) }
            } else {
                if placedSince != nil { cam.lockExposure(false) }
                placedSince = nil
                progress = 0
            }
        case .measuring:
            let el = now - measureStart
            progress = min(1, el / measureDuration)
            secondsLeft = max(0, Int(ceil(measureDuration - el)))
            updateMeasuringHint(faceOK: faceOK, secondOK: secondOK, now: now)
            fireDue(el)
            if el >= measureDuration { finishMeasuring() }
        default: break
        }
    }

    private func startMeasuring(_ now: Double) {
        measureStart = now
        store.setKeepAll(true)
        events = []
        playedCodes = []
        fired = 0
        planned = planChallenges()
        phase = .measuring
        secondsLeft = Int(ceil(measureDuration))
        faceLostSince = nil
        secondLostSince = nil
        measuringCopy()
    }

    /// Random challenges, one per slot of the measurement (so they never collide), in random order.
    private func planChallenges() -> [(t: Double, kind: Planned)] {
        var rng = SystemRandomNumberGenerator()
        var kinds: [Planned] = []
        switch mode {
        case .finger: kinds = [.torch, .torch]
        case .chest: kinds = [.code(ChestDSP.randomCode(using: &rng)), .code(ChestDSP.randomCode(using: &rng))]
        case .wearable: kinds = []
        }
        let flashes = mode == .wearable ? 4 : 3
        var last: FlashColor?
        for _ in 0..<flashes {
            let c = FlashColor.allCases.filter { $0 != last }.randomElement(using: &rng)!
            kinds.append(.flash(c))
            last = c
        }
        kinds.shuffle(using: &rng)
        let lo = 3.5, hi = measureDuration - 3
        let width = (hi - lo) / Double(kinds.count)
        return kinds.enumerated().map { i, k in
            (lo + width * (Double(i) + 0.5 + Double.random(in: -0.2...0.2, using: &rng)), k)
        }
    }

    private func fireDue(_ elapsed: Double) {
        guard let cam = camera else { return }
        while fired < planned.count && planned[fired].t <= elapsed {
            let kind = planned[fired].kind
            fired += 1
            let t = CACurrentMediaTime()
            switch kind {
            case .torch:
                cam.setTorch(false)
                events.append(ChallengeEvent(kind: .torchBlink, t: t))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.camera?.setTorch(true) }
            case .flash(let c):
                let (r, g, b) = c.rgb
                flashColor = Color(red: r, green: g, blue: b)
                events.append(ChallengeEvent(kind: .screenFlash(c), t: t))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.flashColor = nil }
            case .code(let code):
                if let cs = chest { playedCodes.append((cs.playCode(code), code)) }
            }
        }
    }

    private func finishMeasuring() {
        phase = .analyzing
        stopTimer()
        let start = measureStart + 1, end = measureStart + measureDuration
        let snap = store.snapshot()
        let evs = events
        let mode = self.mode
        let th = thresholds
        let codes = playedCodes
        let cs = chest
        let beats = wearable?.snapshot()
        camera?.stop()
        camera = nil
        chest = nil
        flashColor = nil
        setBright(false)

        Task.detached(priority: .userInitiated) {
            var events = evs
            let second: SecondInput
            var secondCoverage = 0.0
            switch mode {
            case .finger:
                let idx = snap.finger.indices.filter { snap.finger[$0].t >= start && snap.finger[$0].t <= end }
                secondCoverage = idx.isEmpty ? 0 : Double(idx.filter { snap.covered[$0] }.count) / Double(idx.count)
                second = .samples(snap.finger)
            case .chest:
                try? await Task.sleep(nanoseconds: 800_000_000) // let the recording catch up
                let (audio, a0) = cs?.audioSnapshot() ?? ([], .nan)
                let accel = cs?.accelSnapshot() ?? []
                cs?.stop()
                for (i, pc) in codes.enumerated() {
                    let d = ChestDSP.detectCode(audio: audio, audioT0: a0, code: pc.code, from: pc.t - 0.15, to: pc.t + 0.6)
                    let r = ChallengeResult(category: .audio, label: "Sound code \(i + 1) (\(pc.code.label)) · acoustic delay",
                                            detected: d.detected, delay: d.time.map { $0 - pc.t }, strength: d.score)
                    events.append(ChallengeEvent(kind: .audioCode(duration: pc.code.duration, result: r), t: pc.t))
                }
                let samples = ChestDSP.chestSamples(audio: audio, audioT0: a0, accel: accel)
                let got = samples.filter { $0.t >= start && $0.t <= end }.count
                secondCoverage = min(1, Double(got) / ((end - start) * ChestDSP.envFs))
                second = .samples(samples)
            case .wearable:
                secondCoverage = beats?.coverage(start: start, end: end) ?? 0
                second = .beats(beats?.beats ?? [])
            }
            let faceIn = snap.face.filter { $0.t >= start && $0.t <= end }.count
            let frames = snap.frontFrames.filter { $0 >= start && $0 <= end }.count
            let faceCoverage = frames > 0 ? min(1, Double(faceIn) / Double(frames)) : 0
            let sortedEvents = events.sorted { $0.t < $1.t }
            let rep = PulseAnalyzer.analyze(face: snap.face, second: second, events: sortedEvents,
                                            start: start, end: end, faceCoverage: faceCoverage,
                                            secondCoverage: secondCoverage, thresholds: th, mode: mode,
                                            faceRegions: snap.alignedRegions, relief: snap.relief)
            Log.report(rep)
            #if DEBUG
            SessionRecorder.save(mode: mode, face: snap.face, second: second, events: sortedEvents,
                                 start: start, end: end, faceCoverage: faceCoverage,
                                 secondCoverage: secondCoverage, faceRegions: snap.alignedRegions, relief: snap.relief, report: rep)
            #endif
            let tok = rep.isHuman ? HumanToken.issue(confidence: rep.confidence) : nil
            if let tok { Log.info("human token issued: \(tok.prefix(16))…") }
            await MainActor.run {
                self.reportDate = Date()
                self.report = rep
                self.token = tok
                if rep.isHuman, let c = self.webChallenge {
                    self.proof = DeviceKey.shared.proof(for: rep, challenge: c)
                    if let p = self.proof { Log.info("proof for \(c.site) signed (\(DeviceKey.shared.kind), \(p.count) chars)") }
                } else {
                    self.proof = nil
                }
                self.store.reset()
                self.phase = .result
            }
        }
    }

    func cancel() {
        flowGeneration += 1
        cleanup()
        phase = .home
    }

    func backToStart() {
        flowGeneration += 1
        wearable?.stopScan()
        report = nil
        token = nil
        if proof != nil { clearChallenge() } // that website got its answer
        phase = .home
    }

    func fail(_ msg: String) {
        Log.error(msg)
        cleanup()
        failMessage = Self.failureCopy(msg)
        phase = .failed
    }

    /// Leaving the app mid-measurement invalidates it (like onPause on Android).
    func didEnterBackground() {
        if [.starting, .placing, .measuring].contains(phase) { cancel() }
    }

    private func cleanup() {
        stopTimer()
        camera?.stop()
        camera = nil
        chest?.stop()
        chest = nil
        flashColor = nil
        setBright(false)
        store.reset()
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - UI helpers

    private func updatePlacingHint(faceOK: Bool, secondOK: Bool, secondGood: Bool) {
        switch mode {
        case .finger:
            if !faceOK {
                prompt = "Look at the screen"
                tip = "Hold the phone about 30 cm away, in good light."
            } else if !secondOK {
                prompt = "Cover the back camera"
                tip = "Rest your fingertip lightly on the main lens and flash."
            } else if !secondGood {
                prompt = "Hold still"
                tip = "Finding your pulse… make sure your finger covers the lens."
            } else {
                prompt = "Hold still"
                tip = "Starting…"
            }
        case .chest:
            if !faceOK {
                prompt = "Look at the screen"
                tip = "Tilt the screen toward you. Your chin can be out of frame."
            } else if !secondOK || !secondGood {
                prompt = "Press the phone to your chest"
                tip = "Bottom edge just left of your breastbone. Stay quiet."
            } else {
                prompt = "Hold still"
                tip = "Starting… you'll hear a few beeps."
            }
        case .wearable:
            if !faceOK {
                prompt = "Look at the screen"
                tip = "Hold the phone about 30 cm away, in good light."
            } else if !secondOK {
                prompt = "Waiting for your sensor"
                tip = "Make sure the strap is snug and touching skin."
            } else {
                prompt = "Hold still"
                tip = "Starting…"
            }
        }
    }

    private func measuringCopy() {
        switch mode {
        case .finger: setCopy("Hold still", "The screen and flash will blink. That's part of the check.")
        case .chest: setCopy("Hold still", "The screen will flash and you'll hear beeps.")
        case .wearable: setCopy("Hold still", "The screen will flash. That's part of the check.")
        }
    }

    /// Assigns only on change, so the 20 Hz tick doesn't republish identical copy.
    private func setCopy(_ p: String, _ t: String) {
        if prompt != p { prompt = p }
        if tip != t { tip = t }
    }

    private func updateMeasuringHint(faceOK: Bool, secondOK: Bool, now: Double) {
        faceLostSince = faceOK ? nil : (faceLostSince ?? now)
        secondLostSince = secondOK ? nil : (secondLostSince ?? now)
        if let since = faceLostSince, now - since > 0.5 {
            setCopy("Look at the screen", "Keep your face in the frame.")
        } else if let since = secondLostSince, now - since > 0.5 {
            switch mode {
            case .finger: setCopy("Put your finger back", "Cover the back camera and flash.")
            case .chest: setCopy("Keep the phone on your chest", "Bottom edge just left of your breastbone.")
            case .wearable: setCopy("Sensor lost", "Make sure the strap is snug and touching skin.")
            }
        } else {
            measuringCopy()
        }
    }

    // Capture errors can originate in older, untranslated capture implementations.
    // Preserve the full diagnostic in the log while keeping the recovery copy in English.
    private static func failureCopy(_ message: String) -> String {
        if message.hasPrefix("Nu ") || message.hasPrefix("Microfonul") {
            if message.localizedCaseInsensitiveContains("microfon") || message.contains("înregistrarea") {
                return "The microphone couldn't start. Close other recording apps and try again."
            }
            return "The camera couldn't start. Close other camera apps and try again."
        }
        if message.hasPrefix("Blițul") || message.hasPrefix("Acest iPhone") || message.hasPrefix("Telefonul") {
            return "This iPhone can't use both cameras and the flash together. Try Chest or Wearable."
        }
        if message.hasPrefix("Camera a fost") {
            return "The camera was interrupted. Let your phone cool down, close other camera apps, and try again."
        }
        if message.hasPrefix("Configurația") || message.hasPrefix("Eroare cameră") {
            return "The camera isn't available right now. Close other camera apps and try again."
        }
        return message
    }

    #if DEBUG
    func startDemoScan(placing: Bool = false) {
        cleanup()
        mode = .finger
        live = Live()
        live.faceOK = true
        live.secondOK = !placing
        live.faceHR = 71
        live.secondHR = 72
        live.secondWave = (0..<180).map { i in
            let phase = (Double(i) / 30 * 1.2).truncatingRemainder(dividingBy: 1)
            return exp(-pow((phase - 0.22) / 0.1, 2)) + 0.3 * exp(-pow((phase - 0.52) / 0.14, 2)) - 0.3
        }
        progress = placing ? 0 : 0.42
        secondsLeft = placing ? 0 : 14
        if placing {
            prompt = "Cover the back camera"
            tip = "Rest your fingertip lightly on the main lens and flash."
        } else {
            measuringCopy()
        }
        phase = placing ? .placing : .measuring
    }
    #endif

    func setBright(_ on: Bool) {
        guard let screen = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.screen else { return }
        if on {
            if savedBrightness == nil { savedBrightness = screen.brightness }
            screen.brightness = 1
            UIApplication.shared.isIdleTimerDisabled = true
        } else {
            if let b = savedBrightness { screen.brightness = b }
            savedBrightness = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }
}
