import XCTest
@testable import PulseCore

final class DSPTests: XCTestCase {
    func testHeartRateOnPulseTrains() {
        for bpm in [55.0, 72.0, 110.0] {
            var s = Synth(seed: UInt64(bpm))
            let beats = s.beats(bpm: bpm, from: 0, to: 25, hrv: 0.01)
            let x = (0..<690).map { Synth.pulse(Double($0) / 30, beats: beats, delay: 0) + 0.05 * s.gauss() }
            let (hr, snr) = DSP.heartRate(DSP.zscore(DSP.bandpass(x)))
            XCTAssertEqual(hr, bpm, accuracy: 2.0, "bpm \(bpm)")
            XCTAssertGreaterThan(snr, 3)
        }
    }

    func testPulseRateLowHeartRateAndHarmonics() {
        // Sharp pulses at 46 bpm put more power into harmonics than into the fundamental.
        var s = Synth(seed: 46)
        let beats = s.beats(bpm: 46, from: 0, to: 25, hrv: 0.02)
        let x = (0..<690).map { Synth.pulse(Double($0) / 30, beats: beats, delay: 0) + 0.05 * s.gauss() }
        let (hr, snr) = DSP.pulseRate(DSP.zscore(DSP.bandpass(x)))
        XCTAssertEqual(hr, 46, accuracy: 3)
        XCTAssertGreaterThan(snr, Thresholds.finger.minSecondSNR)
        let noise = (0..<690).map { _ in s.gauss() }
        XCTAssertLessThan(DSP.pulseRate(DSP.zscore(DSP.bandpass(noise))).snr, Thresholds.finger.minSecondSNR)
    }

    func testPBVCancelsShadingAndGlints() {
        // A strong shading + specular burst on a clean pulse: PBV must keep the pulse, POS loses it.
        var s = Synth(seed: 77)
        let beats = s.beats(bpm: 70, from: -2, to: 27)
        let art = s.artefacts(from: 2, to: 22, bursts: 4, dropouts: 0)
        let (plain, _) = s.faceRegions(times: s.frames(from: 0, to: 24.5), beats: beats, flashes: [], noise: 0.05,
                                       bursts: art.bursts)
        let n = 690
        let r = DSP.resample(plain.map { ($0.t, $0.r) }, start: 1, n: n)
        let g = DSP.resample(plain.map { ($0.t, $0.g) }, start: 1, n: n)
        let b = DSP.resample(plain.map { ($0.t, $0.b) }, start: 1, n: n)
        let truth = DSP.bandpass((0..<n).map { -Synth.pulse(1 + Double($0) / 30, beats: beats, delay: 0) })
        let pbv = DSP.pearson(DSP.bandpass(DSP.pbv(r: r, g: g, b: b)), truth)
        let pos = DSP.pearson(DSP.bandpass(DSP.pos(r: r, g: g, b: b)), truth)
        XCTAssertGreaterThan(pbv, 0.6)
        XCTAssertGreaterThan(pbv, pos + 0.2)
    }

    func testNoPulseHasLowSNR() {
        var s = Synth(seed: 9)
        let x = (0..<690).map { _ in s.gauss() }
        let (_, snr) = DSP.heartRate(DSP.zscore(DSP.bandpass(x)))
        XCTAssertLessThan(snr, 0)
    }

    func testXcorrFindsLag() {
        var s = Synth(seed: 3)
        let beats = s.beats(bpm: 70, from: 0, to: 25)
        let a = DSP.zscore(DSP.bandpass((0..<690).map { Synth.pulse(Double($0) / 30, beats: beats, delay: 0) }))
        let b = DSP.zscore(DSP.bandpass((0..<690).map { Synth.pulse(Double($0) / 30, beats: beats, delay: 0.12) }))
        let (c, lag) = DSP.xcorr(a, b, minLag: -0.25, maxLag: 0.45, signed: false)
        XCTAssertGreaterThan(c, 0.95)
        XCTAssertEqual(lag, 0.12, accuracy: 0.02)
    }

    func testMatchBeatsIsOneToOne() {
        let face = [1.0, 2.0, 3.0]
        let second = [1.10, 1.12, 2.1, 3.1]
        let m = DSP.matchBeats(face: face, second: second, lag: 0.1, tol: 0.15)
        XCTAssertEqual(m.pairs.count, 3)
        XCTAssertEqual(m.ratio, 0.75, accuracy: 1e-9)
    }
}

final class AnalyzerTests: XCTestCase {
    struct Scenario {
        var face: [RGBSample]
        var finger: [RGBSample]
        var events: [ChallengeEvent]
    }

    /// 24 s session like the app: analysis window 1…24 s, 2 torch blinks, 3 colour flashes.
    func makeScenario(seed: UInt64, faceBPM: Double = 72, fingerBPM: Double? = nil, sameHeart: Bool = true,
                      facePulse: Bool = true, respondToFlash: Bool = true, torchResponds: Bool = true) -> Scenario {
        var s = Synth(seed: seed)
        let faceBeats = s.beats(bpm: faceBPM, from: -2, to: 26)
        let fingerBeats = sameHeart ? faceBeats : s.beats(bpm: fingerBPM ?? faceBPM, from: -2, to: 26)
        let flashes = [Synth.FlashAt(t: 6.2, color: .magenta), .init(t: 13.1, color: .yellow), .init(t: 19.4, color: .cyan)]
        let torch = [9.7, 16.3]
        let ft = s.frames(from: 0, to: 24.5)
        let bt = s.frames(from: 0, to: 24.5)
        let face = s.face(times: ft, beats: facePulse ? faceBeats : nil, flashes: flashes, respond: respondToFlash)
        let finger = s.finger(times: bt, beats: fingerBeats, ptt: 0.12, torchOff: torchResponds ? torch : [])
        var events = flashes.map { ChallengeEvent(kind: .screenFlash($0.color), t: $0.t) }
        events += torch.map { ChallengeEvent(kind: .torchBlink, t: $0) }
        return Scenario(face: face, finger: finger, events: events.sorted { $0.t < $1.t })
    }

    func run(_ sc: Scenario) -> AnalysisReport {
        PulseAnalyzer.analyze(face: sc.face, second: .samples(sc.finger), events: sc.events, start: 1, end: 24,
                              faceCoverage: 1, secondCoverage: 1, thresholds: .finger, mode: .finger)
    }

    func describe(_ r: AnalysisReport) -> String {
        r.checks.map { "\($0.passed ? "✓" : "✗") \($0.name): \($0.detail)" }.joined(separator: "\n")
    }

    func testHumanPasses() {
        for seed in 1...5 as ClosedRange<UInt64> {
            let r = run(makeScenario(seed: seed))
            XCTAssertTrue(r.isHuman, "seed \(seed)\n" + describe(r))
            XCTAssertEqual(r.faceHR, r.secondHR, accuracy: 4)
            XCTAssertEqual(r.lag, 0.12, accuracy: 0.05, describe(r))
            if let ptt = r.beatPTT { XCTAssertEqual(ptt, 0.12, accuracy: 0.06) }
        }
    }

    func testPhotoFails() {
        let r = run(makeScenario(seed: 11, facePulse: false))
        XCTAssertFalse(r.isHuman, describe(r))
    }

    func testOtherPersonsFingerDifferentRateFails() {
        let r = run(makeScenario(seed: 12, faceBPM: 72, fingerBPM: 88, sameHeart: false))
        XCTAssertFalse(r.isHuman, describe(r))
    }

    func testOtherPersonsFingerSameRateFails() {
        var fails = 0
        for seed in 20..<30 as Range<UInt64> {
            let r = run(makeScenario(seed: seed, faceBPM: 72, fingerBPM: 72, sameHeart: false))
            if !r.isHuman { fails += 1 }
        }
        XCTAssertGreaterThanOrEqual(fails, 8, "independent hearts at the same mean rate should rarely pass")
    }

    func testReplayedVideoMissesFlashes() {
        let r = run(makeScenario(seed: 13, respondToFlash: false))
        XCTAssertFalse(r.isHuman)
        let flash = r.checks.first { $0.key == .colorFlash }
        XCTAssertEqual(flash?.passed, false)
    }

    func testTorchIgnoredFails() {
        let r = run(makeScenario(seed: 14, torchResponds: false))
        XCTAssertFalse(r.isHuman)
    }

    func testTooLittleData() {
        let r = PulseAnalyzer.analyze(face: [], second: .samples([]), events: [], start: 0, end: 20,
                                      faceCoverage: 0, secondCoverage: 0, thresholds: .finger, mode: .finger)
        XCTAssertFalse(r.isHuman)
        XCTAssertEqual(r.checks.first?.key, .enoughData)
    }

    func testLowRestingHeartRatePasses() {
        var passed = 0
        for seed in 1...6 as ClosedRange<UInt64> where run(makeScenario(seed: seed, faceBPM: 48)).isHuman { passed += 1 }
        XCTAssertGreaterThanOrEqual(passed, 5, "athletes at 48 bpm must pass (Android's filter took −7 dB off them)")
    }

    /// Head-motion bursts and region dropouts: fusing forehead and cheeks must beat the plain mean.
    func testFaceRegionsHelpUnderMotion() {
        var plainPass = 0, regionPass = 0
        for seed in 0..<12 as Range<UInt64> {
            var s = Synth(seed: 400 + seed)
            let heart = s.beats(bpm: Double.random(in: 60...90, using: &s.rng), from: -2, to: 27)
            let fl = [Synth.FlashAt(t: 6.2, color: .magenta), .init(t: 13.1, color: .yellow), .init(t: 19.4, color: .cyan)]
            let art = s.artefacts(from: 1, to: 24)
            let (plain, regions) = s.faceRegions(times: s.frames(from: 0, to: 24.5), beats: heart, flashes: fl, noise: 0.05,
                                                 bursts: art.bursts, dropouts: art.dropouts)
            let finger = s.finger(times: s.frames(from: 0, to: 24.5), beats: heart, ptt: 0.12, torchOff: [9.7, 16.3])
            var ev = fl.map { ChallengeEvent(kind: .screenFlash($0.color), t: $0.t) }
            ev += [9.7, 16.3].map { ChallengeEvent(kind: .torchBlink, t: $0) }
            for useRegions in [false, true] {
                let r = PulseAnalyzer.analyze(face: plain, second: .samples(finger), events: ev, start: 1, end: 24,
                                              faceCoverage: 1, secondCoverage: 1, thresholds: .finger, mode: .finger,
                                              faceRegions: useRegions ? regions : nil)
                if r.isHuman { if useRegions { regionPass += 1 } else { plainPass += 1 } }
                if useRegions { XCTAssertTrue(r.faceMethod.contains("3 regions"), r.faceMethod) }
            }
        }
        XCTAssertGreaterThan(regionPass, plainPass)
        XCTAssertGreaterThanOrEqual(regionPass, 8)
    }

    func testLiveWavesWithRegions() {
        var s = Synth(seed: 5)
        let heart = s.beats(bpm: 75, from: -2, to: 12)
        let (plain, regions) = s.faceRegions(times: s.frames(from: 0, to: 10), beats: heart, flashes: [], noise: 0.05)
        let finger = s.finger(times: s.frames(from: 0, to: 10), beats: heart, ptt: 0.12, torchOff: [])
        let w = PulseAnalyzer.liveWaves(face: plain, second: .samples(finger), now: 9, mode: .finger, faceRegions: regions)
        XCTAssertEqual(w.face.count, 180)
        XCTAssertEqual(w.faceHR ?? 0, 75, accuracy: 8)
    }

    func testLiveWaves() {
        let sc = makeScenario(seed: 2)
        let w = PulseAnalyzer.liveWaves(face: sc.face, second: .samples(sc.finger), now: 8, mode: .finger)
        XCTAssertEqual(w.face.count, 180)
        XCTAssertNotNil(w.secondHR)
        XCTAssertEqual(w.secondHR ?? 0, 72, accuracy: 6)
    }
}

final class ChestTests: XCTestCase {
    func testCodeDetectedInNoise() {
        var rng = SplitMix64(seed: 77)
        let code = ChestDSP.randomCode(using: &rng)
        let wave = ChestDSP.waveform(code)
        var s = Synth(seed: 5)
        var audio = (0..<(48_000 * 3)).map { _ in Float(0.02 * s.gauss()) }
        let at = 48_000 + 1234
        for (i, v) in wave.enumerated() { audio[at + i] += 0.05 * v }
        let t0 = 100.0
        let ref = t0 + Double(48_000) / 48_000
        let d = ChestDSP.detectCode(audio: audio, audioT0: t0, code: code, from: ref - 0.15, to: ref + 0.6)
        XCTAssertTrue(d.detected, "score \(d.score) ok \(d.tonesOk) decoy \(d.decoyScore)")
        XCTAssertEqual(d.time ?? 0, t0 + Double(at) / 48_000, accuracy: 0.006)

        let other = ChestDSP.randomCode(using: &rng)
        let d2 = ChestDSP.detectCode(audio: audio, audioT0: t0, code: other, from: ref - 0.15, to: ref + 0.6)
        XCTAssertFalse(d2.detected)
    }

    func testHeartSoundEnvelopeRate() {
        // Clicks of 60 Hz bursts at 66 bpm should give a 66 bpm envelope.
        var s = Synth(seed: 8)
        let beats = s.beats(bpm: 66, from: 0, to: 20, hrv: 0.01)
        var audio = [Float](repeating: 0, count: 48_000 * 20)
        for b in beats {
            let i0 = Int(b * 48_000)
            for k in 0..<4800 where i0 + k < audio.count {
                audio[i0 + k] += Float(0.3 * sin(2 * Double.pi * 60 * Double(k) / 48_000) * exp(-Double(k) / 1200))
            }
        }
        for i in audio.indices { audio[i] += Float(0.005 * s.gauss()) }
        let env = ChestDSP.heartEnvelope(audio: audio)
        XCTAssertEqual(env.count, 2000)
        let x = DSP.resample(env.indices.map { (Double($0) / 100, env[$0]) }, start: 0, n: 600)
        let (hr, _) = DSP.heartRate(DSP.zscore(DSP.bandpass(x)), harmonic: true)
        XCTAssertEqual(hr, 66, accuracy: 3)
    }
}

final class WearableTests: XCTestCase {
    func testParse() {
        // flags: 16-bit HR, contact supported+detected, RR present
        let data: [UInt8] = [0x01 | 0x02 | 0x04 | 0x10, 72, 0, 0x00, 0x04, 0x33, 0x03]
        let p = HeartRateMeasurement.parse(data)
        XCTAssertEqual(p?.bpm, 72)
        XCTAssertEqual(p?.sensorContact, true)
        XCTAssertEqual(p?.rr.count, 2)
        XCTAssertEqual(p?.rr[0] ?? 0, 1.0, accuracy: 1e-9)
        XCTAssertEqual(p?.rr[1] ?? 0, 819.0 / 1024, accuracy: 1e-9)
        XCTAssertEqual(HeartRateMeasurement.parse([0x00, 60])?.rr, [])
    }

    /// Simulates a strap that sends once per second with random BLE latency.
    func simulateStrap(beats: [Double], seed: UInt64) -> BeatClock {
        var rng = SplitMix64(seed: seed)
        var clock = BeatClock()
        var lastSent = 0
        var t = beats[0] + 0.5
        while t < beats.last! + 1 {
            let idx = beats.lastIndex { $0 <= t } ?? 0
            if idx > lastSent {
                let rr = (lastSent + 1...idx).map { beats[$0] - beats[$0 - 1] }
                lastSent = idx
                let latency = 0.015 + Double.random(in: 0..<0.08, using: &rng)
                clock.add(.init(bpm: 70, sensorContact: true, rr: rr.map { (($0 * 1024).rounded()) / 1024 }),
                          arrival: t + latency)
            }
            t += 1
        }
        return clock
    }

    func testBeatClockReconstructsTimes() {
        var s = Synth(seed: 4)
        let beats = s.beats(bpm: 70, from: 10, to: 40)
        let clock = simulateStrap(beats: beats, seed: 1)
        let rec = clock.beats
        XCTAssertGreaterThan(rec.count, 20)
        // reconstructed beats are late by at most the smallest latency (plus rounding)
        let errs = zip(rec, beats).map { $0 - $1 }
        XCTAssertLessThan(errs.map(abs).max()!, 0.12)
        XCTAssertGreaterThan(clock.coverage(start: 12, end: 38), 0.95)
    }

    func scenario(seed: UInt64, sameHeart: Bool) -> AnalysisReport {
        var s = Synth(seed: seed)
        let heart = s.beats(bpm: 68, from: -2, to: 27)
        let strapHeart = sameHeart ? heart : s.beats(bpm: 68, from: -2, to: 27)
        let flashes = [Synth.FlashAt(t: 7, color: .cyan), .init(t: 14, color: .magenta), .init(t: 19.5, color: .yellow)]
        let face = s.face(times: s.frames(from: 0, to: 24.5), beats: heart, flashes: flashes)
        // ECG R-wave precedes the face pulse by ~0.2 s
        let clock = simulateStrap(beats: strapHeart.map { $0 - 0.2 }, seed: seed)
        let events = flashes.map { ChallengeEvent(kind: .screenFlash($0.color), t: $0.t) }
        return PulseAnalyzer.analyze(face: face, second: .beats(clock.beats), events: events, start: 1, end: 24,
                                     faceCoverage: 1, secondCoverage: clock.coverage(start: 1, end: 24),
                                     thresholds: .wearable, mode: .wearable)
    }

    func testWearableSameHeartPasses() {
        for seed in 1...4 as ClosedRange<UInt64> {
            let r = scenario(seed: seed, sameHeart: true)
            XCTAssertTrue(r.isHuman, r.checks.map { "\($0.passed ? "✓" : "✗") \($0.name): \($0.detail)" }.joined(separator: "\n"))
        }
    }

    func testWearableOtherHeartFails() {
        var fails = 0
        for seed in 30..<40 as Range<UInt64> where !scenario(seed: seed, sameHeart: false).isHuman { fails += 1 }
        XCTAssertGreaterThanOrEqual(fails, 8)
    }
}

final class TokenTests: XCTestCase {
    func testRoundTrip() {
        let tok = HumanToken.issue(confidence: 87)
        XCTAssertTrue(HumanToken.verify(tok))
        XCTAssertFalse(HumanToken.verify(tok + "x"))
        XCTAssertFalse(HumanToken.verify(tok, now: Date().addingTimeInterval(500)))
    }
}
