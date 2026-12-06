import XCTest
@testable import PulseCore

/// Real-data impostors: the face of one recorded session against the second signal of ANOTHER
/// session (time-aligned by the session start, same mode), and the face against its own finger
/// shifted in time (same person, same heart rate and HRV statistics, but the wrong beats).
/// Every such pair must be rejected. Skipped unless `PULSAR_SESSIONS` is set.
final class CrossPairTests: XCTestCase {
    struct Stats { var name: String; var human: Bool; var corr, seg, spread, coverage: Double; var scatter: Double?; var faceHR, secondHR: Double; var trend: Double = 0; var ibiC: Double? = nil; var others = false }

    static func stats(_ r: AnalysisReport, _ name: String) -> Stats {
        var st = Stats(name: name, human: r.isHuman, corr: r.corr, seg: r.segmentCorrMedian, spread: r.lagSpread,
              coverage: r.beatCoverage, scatter: r.delayScatter, faceHR: r.faceHR, secondHR: r.secondHR)
        let d = r.beatDelays
        st.trend = Self.trend(d)
        st.ibiC = r.ibiCorr
        st.others = r.checks.filter { $0.blocking && $0.key != .beatMatch }.allSatisfy(\.passed)
        return st
    }

    /// Theil–Sen slope of the per-beat delays against beat index, times the number of beats.
    static func trend(_ d: [Double]) -> Double {
        guard d.count >= 5 else { return 0 }
        var sl: [Double] = []
        for i in 0..<d.count { for j in (i + 1)..<d.count { sl.append((d[j] - d[i]) / Double(j - i)) } }
        return abs(DSP.median(sl)) * Double(d.count)
    }

    static func line(_ s: Stats) -> String {
        String(format: "%@%@ %-58@ ρ %.2f seg %.2f spread %3.0f ms  coverage %3.0f%%  scatter %@  trend %3.0f ms  ρIBI %@  face %.0f / second %.0f",
               s.human ? "HUMAN" : "  -  ", s.others ? "*" : " ", s.name as NSString, s.corr, s.seg, s.spread * 1000, s.coverage * 100,
               s.scatter.map { String(format: "%3.0f ms", $0 * 1000) } ?? "  - ", s.trend * 1000,
               s.ibiC.map { String(format: "%+.2f", $0) } ?? "  -  ", s.faceHR, s.secondHR)
    }

    /// The second signal and its challenge events (torch / audio) of `b`, moved onto `a`'s clock
    /// with an extra `shift` seconds; flashes stay `a`'s (they belong to the face).
    static func transplant(face a: ReplayTests.Session, second b: ReplayTests.Session, shift: Double) -> (SecondInput, [ChallengeEvent]) {
        let dt = a.start - b.start + shift
        let second: SecondInput
        switch b.second {
        case .samples(let x): second = .samples(x.map { RGBSample(t: $0.t + dt, r: $0.r, g: $0.g, b: $0.b) })
        case .beats(let x): second = .beats(x.map { $0 + dt })
        }
        var ev = a.events.filter { if case .screenFlash = $0.kind { return true } else { return false } }
        ev += b.events.filter { if case .screenFlash = $0.kind { return false } else { return true } }
            .map { ChallengeEvent(kind: $0.kind, t: $0.t + dt) }
        return (second, ev.sorted { $0.t < $1.t })
    }

    func testCrossPairsAreRejected() throws {
        guard let dir = ProcessInfo.processInfo.environment["PULSAR_SESSIONS"] else { throw XCTSkip("set PULSAR_SESSIONS") }
        let url = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        let sessions = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { try? ReplayTests.load($0) }
        func run(_ a: ReplayTests.Session, _ second: SecondInput, _ ev: [ChallengeEvent]) -> AnalysisReport {
            PulseAnalyzer.analyze(face: a.face, second: second, events: ev, start: a.start, end: a.end,
                                  faceCoverage: a.faceCoverage, secondCoverage: a.secondCoverage,
                                  thresholds: a.mode == .finger ? SweepTests.fingerTh : .forMode(a.mode), mode: a.mode, faceRegions: a.regions, relief: a.relief)
        }
        print("\n--- own pairs (genuine) ---")
        for a in sessions {
            print(Self.line(Self.stats(run(a, a.second, a.events), a.name)))
        }
        print("--- cross pairs: face of A + second of B (impostors) ---")
        var accepted: [String] = []
        var total = 0
        for a in sessions {
            for b in sessions where b.name != a.name && b.mode == a.mode {
                let (second, ev) = Self.transplant(face: a, second: b, shift: 0)
                let s = Self.stats(run(a, second, ev), "\(a.name.prefix(22)) face × \(b.name.prefix(22)) second")
                print(Self.line(s)); total += 1
                if s.human { accepted.append(s.name) }
            }
        }
        print("--- own face + own second shifted in time (same person, wrong beats) ---")
        for a in sessions {
            for shift in [-5.3, -2.7, 2.7, 5.3] {
                // circular shift inside the session so the whole window stays covered
                guard case .samples(let x) = a.second else { continue }
                let span = (x.last?.t ?? 0) - (x.first?.t ?? 0) + 1 / DSP.fs
                let t0 = x.first?.t ?? 0
                let moved = x.map { s -> RGBSample in
                    var t = s.t + shift
                    if t > t0 + span { t -= span } else if t < t0 { t += span }
                    return RGBSample(t: t, r: s.r, g: s.g, b: s.b)
                }
                let ev = a.events.map { e -> ChallengeEvent in
                    guard case .torchBlink = e.kind else { return e }
                    var t = e.t + shift
                    if t > t0 + span { t -= span } else if t < t0 { t += span }
                    return ChallengeEvent(kind: e.kind, t: t)
                }.sorted { $0.t < $1.t }
                let s = Self.stats(run(a, .samples(moved), ev), "\(a.name.prefix(22)) shifted \(shift) s")
                print(Self.line(s)); total += 1
                if s.human { accepted.append(s.name) }
            }
        }
        fflush(stdout)
        XCTAssertTrue(accepted.isEmpty, "real impostor pairs accepted (\(accepted.count)/\(total)): \(accepted)")
    }
}
