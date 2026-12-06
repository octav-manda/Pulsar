import XCTest
@testable import PulseCore

final class BeatTimingTests: XCTestCase {
    func testTangentFeetHaveSubsampleTimingAndPositivePolarity() {
        for fs in [30.0, 60.0] {
            let hz = 1.17, shift = 0.31
            let wave = (0..<Int(20 * fs)).map { 4 + 2 * sin(2 * .pi * hz * (Double($0) / fs - shift)) }
            let feet = DSP.pulseFeet(wave, hrHz: hz, fs: fs)
            XCTAssertGreaterThan(feet.count, 20)
            for foot in feet where foot > 1 && foot < 19 {
                let phase = (foot - shift + 1 / (2 * .pi * hz)) * hz
                XCTAssertEqual(phase, phase.rounded(), accuracy: 0.004)
            }
            for (a, b) in zip(feet, feet.dropFirst()) { XCTAssertGreaterThanOrEqual(b - a, 0.6 / hz) }
        }
    }

    func testWeakUpstrokeIsRejected() {
        let wave = (0..<360).map { i in
            (1...10).reduce(0.0) { sum, beat in
                let d = Double(i) / 30 - Double(beat)
                return sum + (beat == 5 ? 0.1 : 1) * exp(-0.5 * pow(d / 0.08, 2))
            }
        }
        let feet = DSP.pulseFeet(wave, hrHz: 1)
        XCTAssertEqual(feet.count, 9)
        XCTAssertFalse(feet.contains { $0 > 4.5 && $0 < 5 })
        XCTAssertEqual(DSP.pulseFeet([Double](repeating: 1, count: 100), hrHz: 1), [])
        XCTAssertEqual(DSP.pulseFeet(wave, hrHz: .nan), [])
        XCTAssertEqual(DSP.pulseFeet(wave, hrHz: 1, fs: 0), [])
        XCTAssertEqual(DSP.pulseFeet([0, 1, .nan, 2, 0], hrHz: 1), [])
    }

    func testAlignmentMaximisesMonotoneMatches() {
        let a = DSP.alignBeats(face: [1, 1.2], second: [1.12, 1.3], lag: 0, tol: 0.15)
        XCTAssertEqual(a.pairs.count, 2)
        XCTAssertEqual(a.indexPairs.map(\.face), [0, 1])
        XCTAssertEqual(a.indexPairs.map(\.second), [0, 1])
        XCTAssertEqual(a.coverage, 1)
        let b = DSP.alignBeats(face: [1, 2, 3], second: [1.1, 1.12, 2.1, 3.1], lag: 0.1, tol: 0.15)
        XCTAssertEqual(b.pairs.count, 3)
        XCTAssertEqual(b.indexPairs.map(\.second), [0, 2, 3])
        XCTAssertEqual(b.coverage, 6.0 / 7, accuracy: 1e-12)
        XCTAssertEqual(b.faceIBI, [1])
        XCTAssertEqual(b.secondIBI.count, 1)
    }

    func testMissingBeatsNeverBecomeLongIBIs() {
        let a = DSP.alignBeats(face: [1, 2, 4, 5, 6, 8], second: [1.1, 2.1, 3.1, 4.1, 5.1, 7.1, 8.1],
                               lag: 0.1, tol: 0.15)
        XCTAssertEqual(a.pairs.count, 5)
        XCTAssertEqual(a.coverage, 10.0 / 13, accuracy: 1e-12)
        XCTAssertEqual(a.faceIBI, [1, 1])
        XCTAssertEqual(a.secondIBI.count, 2)
        XCTAssertNil(a.ibiCorr)
        XCTAssertEqual(a.ibiMAE ?? -1, 0, accuracy: 1e-12)
        XCTAssertEqual(a.medianDelay ?? -1, 0.1, accuracy: 1e-12)
        XCTAssertEqual(a.delayScatter ?? -1, 0, accuracy: 1e-12)
    }

    func testTimingStatisticsAndConstantOffset() {
        let face = [0.0, 1, 2.1, 3.05, 4.2, 5.3, 6.25]
        let delays = [0.1, 0.12, 0.08, 0.15, 0.1, 0.08, 0.12]
        let second = zip(face, delays).map(+)
        let a = DSP.alignBeats(face: face, second: second, lag: 0.1, tol: 0.1)
        XCTAssertEqual(a.delays.count, 7)
        XCTAssertEqual(a.medianDelay ?? -1, 0.1, accuracy: 1e-12)
        XCTAssertEqual(a.delayScatter ?? -1, 1.4826 * 0.02, accuracy: 1e-12)
        XCTAssertEqual(a.ibiMAE ?? -1, 0.04, accuracy: 1e-12)
        XCTAssertNotNil(a.ibiCorr)
        let shifted = DSP.alignBeats(face: face.map { $0 + 100 }, second: second.map { $0 + 100.3 },
                                     lag: 0.4, tol: 0.1)
        XCTAssertEqual(shifted.coverage, a.coverage)
        XCTAssertEqual(shifted.delayScatter ?? -1, a.delayScatter ?? -2, accuracy: 1e-12)
        XCTAssertEqual(shifted.ibiMAE ?? -1, a.ibiMAE ?? -2, accuracy: 1e-12)
        let drift = DSP.alignBeats(face: face, second: face.enumerated().map { $0.element + Double($0.offset) * 0.1 },
                                   lag: 0.1, tol: 0.11)
        XCTAssertLessThan(drift.coverage, 0.5)
    }

    func testInvalidAlignmentAndEmptyInputs() {
        XCTAssertEqual(DSP.alignBeats(face: [], second: [1], lag: 0, tol: 0.1).coverage, 0)
        XCTAssertEqual(DSP.alignBeats(face: [1, 1], second: [1], lag: 0, tol: 0.1).pairs.count, 0)
        XCTAssertEqual(DSP.alignBeats(face: [2, 1], second: [1], lag: 0, tol: 0.1).pairs.count, 0)
        XCTAssertEqual(DSP.alignBeats(face: [1], second: [.infinity], lag: 0, tol: 0.1).pairs.count, 0)
        XCTAssertNil(DSP.alignBeats(face: [1], second: [1], lag: 0, tol: -1).medianDelay)
    }

    func testSameMeanRateDoesNotImplySameBeatTiming() {
        let intervals = [0.9, 0.85, 0.85, 0.9, 1, 1.1, 1.15, 1.15, 1.1, 1]
        var face = [1.0]
        for i in 0..<30 { face.append(face.last! + intervals[i % intervals.count]) }
        let same = DSP.alignBeats(face: face, second: face.map { $0 + 0.12 }, lag: 0.12, tol: 0.15)
        let other = DSP.alignBeats(face: face, second: (1...31).map { Double($0) + 0.12 }, lag: 0.12, tol: 0.15)
        XCTAssertEqual(face.last! - face[0], 30, accuracy: 1e-12)
        XCTAssertEqual(same.coverage, 1)
        XCTAssertEqual(same.ibiCorr ?? 0, 1, accuracy: 1e-12)
        XCTAssertEqual(same.ibiMAE ?? -1, 0, accuracy: 1e-12)
        XCTAssertLessThan(other.coverage, 0.7)
    }

    func testTimingGateIsConfigurableAndLegacyRateGateRemainsAvailable() {
        let sc = AnalyzerTests().makeScenario(seed: 2)
        var thresholds = Thresholds.finger
        thresholds.minBeatCoverage = 1.01
        func analyze() -> AnalysisReport {
            PulseAnalyzer.analyze(face: sc.face, second: .samples(sc.finger), events: sc.events,
                                  start: 1, end: 24, faceCoverage: 1, secondCoverage: 1,
                                  thresholds: thresholds, mode: .finger)
        }
        let blocked = analyze()
        XCTAssertFalse(blocked.isHuman)
        XCTAssertEqual(blocked.checks.first { $0.key == .beatMatch }?.blocking, true)
        thresholds.useBeatTimingGate = false
        let legacy = analyze()
        XCTAssertTrue(legacy.isHuman)
        XCTAssertEqual(legacy.checks.first { $0.key == .beatMatch }?.blocking, false)
        XCTAssertEqual(legacy.checks.first { $0.key == .sameRate }?.blocking, true)
        XCTAssertEqual(blocked.beatCoverage, legacy.beatCoverage)
        XCTAssertEqual(blocked.beatDelays, legacy.beatDelays)
    }

    func testFaceExtractionAndRateAreIndependentOfSecondSource() {
        let sc = AnalyzerTests().makeScenario(seed: 2)
        let a = AnalyzerTests().run(sc)
        var synth = Synth(seed: 991)
        let other = synth.beats(bpm: 120, from: -2, to: 26)
        let finger = synth.finger(times: synth.frames(from: 0, to: 24.5), beats: other, ptt: 0.12, torchOff: [9.7, 16.3])
        let b = AnalyzerTests().run(.init(face: sc.face, finger: finger, events: sc.events))
        XCTAssertEqual(a.faceWave, b.faceWave)
        XCTAssertEqual(a.faceHR, b.faceHR)
        XCTAssertEqual(a.faceSNR, b.faceSNR)
    }
}
