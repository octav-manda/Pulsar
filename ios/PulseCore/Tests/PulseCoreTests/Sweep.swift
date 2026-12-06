import XCTest
@testable import PulseCore

/// Exploratory: prints pass rates; run with `PULSAR_SWEEP=1 swift test -c release --filter Sweep`.
/// `PULSAR_DIAG=1` additionally prints which blocking checks failed.
final class SweepTests: XCTestCase {
    static let noises = [0.05, 0.08, 0.12, 0.16, 0.2]
    static let N = 40
    var diag: Bool { ProcessInfo.processInfo.environment["PULSAR_DIAG"] != nil }

    /// The original sweep (plain whole-face series), kept unchanged so numbers stay comparable.
    func testSweep() throws {
        guard ProcessInfo.processInfo.environment["PULSAR_SWEEP"] != nil else { throw XCTSkip("set PULSAR_SWEEP=1") }
        for noise in Self.noises {
            var human = 0, impostor = 0, wearH = 0, wearI = 0
            let N = Self.N
            var fails = Fails()
            for seed in 0..<UInt64(N) {
                for same in [true, false] {
                    var s = Synth(seed: seed * 7 + (same ? 1 : 2))
                    let heart = s.beats(bpm: Double.random(in: 58...100, using: &s.rng), from: -2, to: 27)
                    let other = s.beats(bpm: 60 / ((heart[5] - heart[4])), from: -2, to: 27)
                    let fl = [Synth.FlashAt(t: 6.2, color: .magenta), .init(t: 13.1, color: .yellow), .init(t: 19.4, color: .cyan)]
                    let face = s.face(times: s.frames(from: 0, to: 24.5), beats: heart, flashes: fl, noise: noise)
                    let fingerBeats = same ? heart : other
                    let finger = s.finger(times: s.frames(from: 0, to: 24.5), beats: fingerBeats, ptt: 0.12, torchOff: [9.7, 16.3])
                    var ev = fl.map { ChallengeEvent(kind: .screenFlash($0.color), t: $0.t) }
                    ev += [9.7, 16.3].map { ChallengeEvent(kind: .torchBlink, t: $0) }
                    let r = PulseAnalyzer.analyze(face: face, second: .samples(finger), events: ev, start: 1, end: 24,
                                                  faceCoverage: 1, secondCoverage: 1, thresholds: SweepTests.fingerTh, mode: .finger)
                    if r.isHuman { if same { human += 1 } else { impostor += 1 } }
                    fails.add(r, same: same, tag: "F")
                    let w = WearableTests().simulateStrap(beats: fingerBeats.map { $0 - 0.2 }, seed: seed)
                    let rw = PulseAnalyzer.analyze(face: face, second: .beats(w.beats), events: Array(ev.prefix(3)), start: 1, end: 24,
                                                   faceCoverage: 1, secondCoverage: 1, thresholds: .wearable, mode: .wearable)
                    if rw.isHuman { if same { wearH += 1 } else { wearI += 1 } }
                    fails.add(rw, same: same, tag: "W")
                }
            }
            print(String(format: "noise %.2f  finger: human %d/%d impostor %d/%d   wearable: human %d/%d impostor %d/%d",
                         noise, human, N, impostor, N, wearH, N, wearI, N))
            if diag { print("    " + fails.summary) }
        }
    }

    /// Multi-region face (forehead + two cheeks), with and without head-motion bursts and region
    /// dropouts, analysed from the plain whole-face mean vs. from the regions. Impostors: another
    /// person's heart at a similar rate, and the same heart rate exactly (`same-bpm`).
    func testRegionSweep() throws {
        guard ProcessInfo.processInfo.environment["PULSAR_SWEEP"] != nil else { throw XCTSkip("set PULSAR_SWEEP=1") }
        for artefacts in [false, true] {
            print(artefacts ? "--- regions + motion bursts + dropouts ---" : "--- regions, no artefacts ---")
            for noise in Self.noises {
                var line = String(format: "noise %.2f", noise)
                for mode in [SecondMode.finger, .wearable] {
                    var hp = 0, hr = 0, ip = 0, ir = 0, sp = 0, sr = 0
                    var fails = Fails()
                    for seed in 0..<UInt64(Self.N) {
                        for kind in 0..<3 { // 0 human, 1 impostor similar rate, 2 impostor same mean rate
                            let c = regionCase(seed: seed, kind: kind, noise: noise, artefacts: artefacts)
                            let rp = analyze(c, mode: mode, regions: false)
                            let rr = analyze(c, mode: mode, regions: true)
                            switch kind {
                            case 0: hp += rp.isHuman ? 1 : 0; hr += rr.isHuman ? 1 : 0
                            case 1: ip += rp.isHuman ? 1 : 0; ir += rr.isHuman ? 1 : 0
                            default: sp += rp.isHuman ? 1 : 0; sr += rr.isHuman ? 1 : 0
                            }
                            fails.add(rr, same: kind == 0, tag: "R")
                            if kind > 0, mode == .finger { impNote(rp, "R\(kind) plain n\(noise) s\(seed)"); impNote(rr, "R\(kind) reg n\(noise) s\(seed)") }
                        }
                    }
                    line += String(format: "  %@: human %2d→%2d  imp %d→%d  same-bpm %d→%d", mode.shortName.lowercased(),
                                   hp, hr, ip, ir, sp, sr)
                    if diag { line += "\n    " + fails.summary }
                }
                print(line)
            }
        }
    }

    /// Hard cases on the plain whole-face series: resting rates of fit people (44–56 bpm, sharp
    /// pulses with strong harmonics), and very regular hearts (HRV 0.01) where another person at the
    /// same nominal rate stays in phase for most of the recording.
    func testHardCaseSweep() throws {
        guard ProcessInfo.processInfo.environment["PULSAR_SWEEP"] != nil else { throw XCTSkip("set PULSAR_SWEEP=1") }
        for (name, lo, hi, hrv) in [("low HR 44-56 bpm", 44.0, 56.0, 0.03), ("low HRV (0.01), same nominal bpm", 58.0, 100.0, 0.01)] {
            print("--- \(name) ---")
            for noise in [0.08, 0.16] {
                var hf = 0, hw = 0, imf = 0, imw = 0
                var fails = Fails()
                for seed in 0..<UInt64(Self.N) {
                    for same in [true, false] {
                        var s = Synth(seed: 3000 + seed * 3 + (same ? 0 : 1))
                        let bpm = Double.random(in: lo...hi, using: &s.rng)
                        let heart = s.beats(bpm: bpm, from: -2, to: 27, hrv: hrv)
                        let other = s.beats(bpm: hrv < 0.02 ? bpm : 60 / (heart[5] - heart[4]), from: -2, to: 27, hrv: hrv)
                        let fl = [Synth.FlashAt(t: 6.2, color: .magenta), .init(t: 13.1, color: .yellow), .init(t: 19.4, color: .cyan)]
                        let face = s.face(times: s.frames(from: 0, to: 24.5), beats: heart, flashes: fl, noise: noise)
                        let fb = same ? heart : other
                        let finger = s.finger(times: s.frames(from: 0, to: 24.5), beats: fb, ptt: 0.12, torchOff: [9.7, 16.3])
                        var ev = fl.map { ChallengeEvent(kind: .screenFlash($0.color), t: $0.t) }
                        ev += [9.7, 16.3].map { ChallengeEvent(kind: .torchBlink, t: $0) }
                        let r = PulseAnalyzer.analyze(face: face, second: .samples(finger), events: ev, start: 1, end: 24,
                                                      faceCoverage: 1, secondCoverage: 1, thresholds: SweepTests.fingerTh, mode: .finger)
                        let w = WearableTests().simulateStrap(beats: fb.map { $0 - 0.2 }, seed: seed)
                        let rw = PulseAnalyzer.analyze(face: face, second: .beats(w.beats), events: Array(ev.prefix(3)), start: 1, end: 24,
                                                       faceCoverage: 1, secondCoverage: 1, thresholds: .wearable, mode: .wearable)
                        if same { hf += r.isHuman ? 1 : 0; hw += rw.isHuman ? 1 : 0 } else { imf += r.isHuman ? 1 : 0; imw += rw.isHuman ? 1 : 0 }
                        fails.add(r, same: same, tag: "F"); fails.add(rw, same: same, tag: "W")
                        if !same { impNote(r, "H n\(noise) s\(seed)") }
                    }
                }
                print(String(format: "noise %.2f  finger: human %d/%d impostor %d/%d   wearable: human %d/%d impostor %d/%d",
                             noise, hf, Self.N, imf, Self.N, hw, Self.N, imw, Self.N))
                if diag { print("    " + fails.summary) }
            }
        }
    }

    struct RegionCase {
        var plain: [RGBSample]
        var regions: [FaceRegions]
        var finger: [RGBSample]
        var strapBeats: [Double]
        var events: [ChallengeEvent]
    }

    func regionCase(seed: UInt64, kind: Int, noise: Double, artefacts: Bool) -> RegionCase {
        var s = Synth(seed: 10_000 + seed * 11 + UInt64(kind))
        let bpm = Double.random(in: 58...100, using: &s.rng)
        let heart = s.beats(bpm: bpm, from: -2, to: 27)
        let other: [Double]
        switch kind {
        case 1: other = s.beats(bpm: 60 / (heart[5] - heart[4]), from: -2, to: 27)
        case 2: other = s.beats(bpm: bpm, from: -2, to: 27)
        default: other = heart
        }
        let fl = [Synth.FlashAt(t: 6.2, color: .magenta), .init(t: 13.1, color: .yellow), .init(t: 19.4, color: .cyan)]
        let art = artefacts ? s.artefacts(from: 1, to: 24) : (bursts: [], dropouts: [])
        let (plain, regs) = s.faceRegions(times: s.frames(from: 0, to: 24.5), beats: heart, flashes: fl, noise: noise,
                                          bursts: art.bursts, dropouts: art.dropouts)
        let finger = s.finger(times: s.frames(from: 0, to: 24.5), beats: other, ptt: 0.12, torchOff: [9.7, 16.3])
        var ev = fl.map { ChallengeEvent(kind: .screenFlash($0.color), t: $0.t) }
        ev += [9.7, 16.3].map { ChallengeEvent(kind: .torchBlink, t: $0) }
        let strap = WearableTests().simulateStrap(beats: other.map { $0 - 0.2 }, seed: seed).beats
        return RegionCase(plain: plain, regions: regs, finger: finger, strapBeats: strap, events: ev)
    }

    func analyze(_ c: RegionCase, mode: SecondMode, regions: Bool) -> AnalysisReport {
        if mode == .wearable {
            return PulseAnalyzer.analyze(face: c.plain, second: .beats(c.strapBeats), events: Array(c.events.prefix(3)),
                                         start: 1, end: 24, faceCoverage: 1, secondCoverage: 1, thresholds: .wearable,
                                         mode: .wearable, faceRegions: regions ? c.regions : nil)
        }
        return PulseAnalyzer.analyze(face: c.plain, second: .samples(c.finger), events: c.events, start: 1, end: 24,
                                     faceCoverage: 1, secondCoverage: 1, thresholds: SweepTests.fingerTh, mode: .finger,
                                     faceRegions: regions ? c.regions : nil)
    }

    /// `.finger`, optionally overridden for calibration runs via
    /// PULSAR_TH="corr=0.45,spread=0.08,scatter=0.075,coverage=0.6,seg=0.25,lp=1.5,snr=-2".
    static var fingerTh: Thresholds {
        var t = Thresholds.finger
        for kv in (ProcessInfo.processInfo.environment["PULSAR_TH"] ?? "").split(separator: ",") {
            let p = kv.split(separator: "="); guard p.count == 2, let v = Double(p[1]) else { continue }
            switch p[0] {
            case "corr": t.minCorr = v
            case "spread": t.maxLagSpread = v
            case "spreadStrong": t.maxLagSpreadStrong = v
            case "lagMin": t.lagMin = v
            case "scatterSteady": t.maxBeatDelayScatterSteady = v
            case "lagMax": t.lagMax = v
            case "scatterStrong": t.maxBeatDelayScatterStrong = v
            case "strong": t.strongCorr = v
            case "scatter": t.maxBeatDelayScatter = v
            case "coverage": t.minBeatCoverage = v
            case "seg": t.minSegmentCorr = v
            case "lp": t.beatPeakLowpass = v
            case "snr": t.minFaceSNR = v
            default: break
            }
        }
        return t
    }

    func impNote(_ r: AnalysisReport, _ tag: String) {
        guard ProcessInfo.processInfo.environment["PULSAR_IMP"] != nil, r.isHuman else { return }
        print(String(format: "IMP %@ ρ %.2f seg %.2f spread %.0f cov %.0f%% scatter %.0f faceSNR %.1f face %.1f second %.1f trend %.0f",
                     tag, r.corr, r.segmentCorrMedian, r.lagSpread * 1000, r.beatCoverage * 100, (r.delayScatter ?? 9) * 1000, r.faceSNR, r.faceHR, r.secondHR, CrossPairTests.trend(r.beatDelays) * 1000))
    }

    /// Counts failed blocking checks of humans and passes of impostors.
    struct Fails {
        var human: [String: Int] = [:]
        var impostorPass: [String: Int] = [:]
        mutating func add(_ r: AnalysisReport, same: Bool, tag: String) {
            if same {
                for c in r.checks where c.blocking && !c.passed { human["\(tag):\(c.key.rawValue)", default: 0] += 1 }
            } else if r.isHuman {
                impostorPass[tag, default: 0] += 1
            }
        }
        var summary: String {
            "human fails " + human.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
                + "  impostor passes " + impostorPass.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        }
    }
}
