import XCTest
@testable import PulseCore

/// Re-analyses real sessions recorded by the app. Skipped unless `PULSAR_SESSIONS` points at a
/// directory of session JSON files, e.g.
///     PULSAR_SESSIONS=~/pulsar-sessions swift test --filter ReplayTests
/// Prints the full report per file (with and without face regions when the file has them) next
/// to the verdict the app recorded.
final class ReplayTests: XCTestCase {
    struct Session {
        var name: String
        var mode: SecondMode
        var start: Double, end: Double
        var faceCoverage: Double, secondCoverage: Double
        var face: [RGBSample]
        var second: SecondInput
        var regions: [FaceRegions]?
        var events: [ChallengeEvent]
        var recordedHuman: Bool?
        var recordedConfidence: Double?
        var device: String?
        var relief: [ReliefSample]? = nil
    }

    func testReplaySessions() throws {
        guard let dir = ProcessInfo.processInfo.environment["PULSAR_SESSIONS"] else {
            throw XCTSkip("set PULSAR_SESSIONS to a directory of recorded session JSON files")
        }
        let url = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        let files = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertFalse(files.isEmpty, "no .json files in \(url.path)")
        var agree = 0, total = 0
        for f in files {
            let s: Session
            do { s = try Self.load(f) } catch {
                print("✗ \(f.lastPathComponent): cannot parse (\(error))")
                continue
            }
            let th = Thresholds.forMode(s.mode)
            let plain = PulseAnalyzer.analyze(face: s.face, second: s.second, events: s.events, start: s.start, end: s.end,
                                              faceCoverage: s.faceCoverage, secondCoverage: s.secondCoverage,
                                              thresholds: th, mode: s.mode, relief: s.relief)
            print("\n=== \(s.name)  mode \(s.mode.rawValue)  device \(s.device ?? "?")  \(String(format: "%.1f s", s.end - s.start))"
                  + "  recorded: \(s.recordedHuman.map { $0 ? "HUMAN" : "NOT HUMAN" } ?? "?")"
                  + (s.recordedConfidence.map { String(format: " %.0f%%", $0) } ?? ""))
            print(Self.describe(plain, title: "whole face"))
            var final = plain
            if let regs = s.regions, !regs.isEmpty {
                let r = PulseAnalyzer.analyze(face: s.face, second: s.second, events: s.events, start: s.start, end: s.end,
                                              faceCoverage: s.faceCoverage, secondCoverage: s.secondCoverage,
                                              thresholds: th, mode: s.mode, faceRegions: regs, relief: s.relief)
                print(Self.describe(r, title: "face regions"))
                final = r
            }
            if let rec = s.recordedHuman { total += 1; if rec == final.isHuman { agree += 1 } }
            fflush(stdout) // XCTest may cut unflushed output when the process ends
        }
        print("\nverdict agrees with the recorded one in \(agree)/\(total) sessions")
        fflush(stdout)
    }

    static func describe(_ r: AnalysisReport, title: String) -> String {
        var lines = ["-- \(title): \(r.isHuman ? "HUMAN" : "NOT HUMAN")  confidence \(String(format: "%.0f", r.confidence))  [\(r.faceMethod)]"]
        lines.append(String(format: "   face %.1f bpm (SNR %.1f dB)  second %.1f bpm (SNR %.1f dB, %@)", r.faceHR, r.faceSNR,
                            r.secondHR, r.secondSNR, r.channel))
        lines.append(String(format: "   ρ %.2f lag %+.0f ms  segments median ρ %.2f spread %.0f ms  beats matched %.0f%%",
                            r.corr, r.lag * 1000, r.segmentCorrMedian, r.lagSpread * 1000, r.ibiMatchRatio * 100)
                     + (r.ibiCorr.map { String(format: " ρ IBI %.2f", $0) } ?? "")
                     + (r.beatPTT.map { String(format: " PTT %+.0f ms", $0 * 1000) } ?? ""))
        for c in r.checks {
            lines.append("   \(c.passed ? "✓" : "✗")\(c.blocking ? " " : "°") \(c.name): \(c.detail)")
        }
        for c in r.challenges {
            lines.append("   · \(c.label): \(c.detected ? "detected" : "missed")"
                         + (c.delay.map { String(format: " after %.0f ms", $0 * 1000) } ?? "")
                         + String(format: " (strength %.2f)", c.strength))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Parsing

    enum ParseError: Error { case missing(String), bad(String) }

    static func num(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        return nil
    }

    static func load(_ url: URL) throws -> Session {
        let data = try Data(contentsOf: url)
        guard let j = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ParseError.bad("not an object") }
        guard let modeS = j["mode"] as? String, let mode = SecondMode(rawValue: modeS) else { throw ParseError.missing("mode") }
        guard let start = num(j["start"]), let end = num(j["end"]) else { throw ParseError.missing("start/end") }
        func samples(_ key: String) -> [RGBSample] {
            (j[key] as? [[Any]] ?? []).compactMap { a in
                guard a.count >= 4, let t = num(a[0]), let r = num(a[1]), let g = num(a[2]), let b = num(a[3]) else { return nil }
                return RGBSample(t: t, r: r, g: g, b: b)
            }
        }
        let face = samples("face")
        let second: SecondInput
        if mode == .wearable {
            second = .beats((j["beats"] as? [Any] ?? []).compactMap(num))
        } else {
            second = .samples(samples("second"))
        }
        var regions: [FaceRegions]?
        if let rows = j["faceRegions"] as? [[Any]] {
            regions = rows.compactMap(parseRegionRow)
        }
        var events: [ChallengeEvent] = []
        for e in j["events"] as? [[String: Any]] ?? [] {
            guard let type = e["type"] as? String, let t = num(e["t"]) else { continue }
            switch type {
            case "torch": events.append(ChallengeEvent(kind: .torchBlink, t: t))
            case "flash":
                if let c = (e["color"] as? String).flatMap(FlashColor.init(rawValue:)) {
                    events.append(ChallengeEvent(kind: .screenFlash(c), t: t))
                }
            case "audio":
                let res = ChallengeResult(category: .audio, label: "Sound code", detected: e["detected"] as? Bool ?? false,
                                          delay: num(e["delay"]), strength: num(e["strength"]) ?? 0)
                events.append(ChallengeEvent(kind: .audioCode(duration: num(e["duration"]) ?? 0.4, result: res), t: t))
            default: continue
            }
        }
        // PULSAR_DUR=<seconds>: replay as if the scan had been that long (the analysis window starts 1 s
        // into the scan, so it is DUR − 1 s); challenges too close to the new end are dropped.
        var cut = end
        if let d = ProcessInfo.processInfo.environment["PULSAR_DUR"].flatMap(Double.init) {
            cut = min(end, start + d - 1)
            // A challenge's artefact (finger black, face tinted) must stay masked, so never cut through
            // one: end just before any challenge that would fall in the last 1.5 s (the app plans none there).
            if let e = events.filter({ $0.t > cut - 1.5 && $0.t < cut + 1.5 }).map(\.t).min() { cut = min(cut, e - 0.2) }
            events = events.filter { $0.t < cut }
        }
        return Session(name: url.lastPathComponent, mode: mode, start: start, end: cut,
                       faceCoverage: num(j["faceCoverage"]) ?? 1, secondCoverage: num(j["secondCoverage"]) ?? 1,
                       face: face, second: second, regions: regions, events: events.sorted { $0.t < $1.t },
                       recordedHuman: j["isHuman"] as? Bool, recordedConfidence: num(j["confidence"]),
                       device: j["device"] as? String,
                       relief: (j["relief"] as? [[Any]])?.compactMap { r in
                           r.count >= 3 ? num(r[0]).flatMap { t in num(r[1]).flatMap { v in num(r[2]).map { ReliefSample(t: t, relief: v, valid: $0) } } } : nil })
    }

    /// [t, r0,g0,b0, r1,g1,b1, r2,g2,b2, s0,s1,s2]; a missing region has its triplet written as
    /// null values (three nulls, or a single null in place of the triplet).
    static func parseRegionRow(_ a: [Any]) -> FaceRegions? {
        guard let t = num(a.first) else { return nil }
        let rest = Array(a.dropFirst())
        var regs: [RGBSample?] = []
        var i = 0
        if rest.count == 12 {
            for k in 0..<3 {
                let v = rest[(3 * k)..<(3 * k + 3)].map(num)
                if let r = v[0], let g = v[1], let b = v[2] { regs.append(RGBSample(t: t, r: r, g: g, b: b)) } else { regs.append(nil) }
            }
            i = 9
        } else {
            for _ in 0..<3 {
                guard i < rest.count else { regs.append(nil); continue }
                if num(rest[i]) == nil { regs.append(nil); i += 1; continue }
                guard i + 2 < rest.count, let r = num(rest[i]), let g = num(rest[i + 1]), let b = num(rest[i + 2]) else { return nil }
                regs.append(RGBSample(t: t, r: r, g: g, b: b)); i += 3
            }
        }
        let skin = rest.dropFirst(i).map { num($0) ?? 0 }
        return FaceRegions(t: t, regions: regs, skinFraction: skin.count >= 3 ? Array(skin.prefix(3)) : skin + [Double](repeating: 0, count: 3 - skin.count))
    }

    /// The parser itself is exercised without recordings.
    func testRegionRowParsing() {
        let full: [Any] = [1.5, 150, 100, 80, NSNull(), NSNull(), NSNull(), 140, 98, 82, 0.9, 0.1, 0.8]
        let r = Self.parseRegionRow(full)
        XCTAssertEqual(r?.regions.count, 3)
        XCTAssertNotNil(r?.regions[0] ?? nil)
        XCTAssertNil(r?.regions[1] ?? nil)
        XCTAssertEqual(r?.regions[2]?.g ?? 0, 98)
        XCTAssertEqual(r?.skinFraction, [0.9, 0.1, 0.8])
        let compact: [Any] = [2.0, NSNull(), 150, 100, 80, 140, 98, 82, 0.1, 0.9, 0.8]
        let c = Self.parseRegionRow(compact)
        XCTAssertNil(c?.regions[0] ?? nil)
        XCTAssertEqual(c?.regions[1]?.r ?? 0, 150)
        XCTAssertEqual(c?.skinFraction, [0.1, 0.9, 0.8])
    }
}
