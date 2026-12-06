import Foundation
import os
import PulseCore

/// Everything technical goes here, not on screen. Visible in Console.app (subsystem ro.upb.pulsar.ios),
/// in Xcode, and with `xcrun devicectl device process launch --console …`.
enum Log {
    private static let logger = Logger(subsystem: "ro.upb.pulsar.ios", category: "scan")

    static func info(_ msg: String) {
        logger.notice("\(msg, privacy: .public)")
        #if DEBUG
        print("[pulsar] " + msg)
        #endif
    }

    static func error(_ msg: String) {
        logger.error("\(msg, privacy: .public)")
        #if DEBUG
        print("[pulsar] ERROR " + msg)
        #endif
    }

    static func report(_ r: AnalysisReport) {
        var lines = [String(format: "RESULT %@ · mode %@ · confidence %.0f%%", r.isHuman ? "HUMAN" : "REJECTED", r.mode.shortName, r.confidence)]
        lines.append(String(format: "face %.1f bpm (SNR %.1f dB) · %@ %.1f bpm (SNR %.1f dB, %@)",
                            r.faceHR, r.faceSNR, r.mode.shortName.lowercased(), r.secondHR, r.secondSNR, r.channel))
        lines.append(String(format: "ρ %.2f · lag %+.0f ms · segments ρ %.2f, spread %.0f ms · coverage face %.0f%% second %.0f%%",
                            r.corr, r.lag * 1000, r.segmentCorrMedian, r.lagSpread * 1000, r.faceCoverage * 100, r.secondCoverage * 100))
        lines.append("face signal: \(r.faceMethod)")
        lines.append(r.faceRelief.map { String(format: "face relief %.1f mm (%d depth frames)", $0 * 1000, r.reliefSamples) }
                     ?? "face relief: not measured (\(r.reliefSamples) depth frames)")
        lines.append(String(format: "beat coverage %.0f%%", r.beatCoverage * 100)
                     + (r.delayScatter.map { String(format: " · delay scatter %.0f ms", $0 * 1000) } ?? "")
                     + (r.ibiMAE.map { String(format: " · IBI error %.0f ms", $0 * 1000) } ?? ""))
        lines.append(String(format: "beats matched %.0f%%", r.ibiMatchRatio * 100)
                     + (r.ibiCorr.map { String(format: " · IBI ρ %.2f", $0) } ?? "")
                     + (r.beatPTT.map { String(format: " · beat delay %+.0f ms", $0 * 1000) } ?? ""))
        for c in r.checks {
            lines.append("  \(c.passed ? "✓" : (c.blocking ? "✗" : "–")) \(c.name): \(c.detail)\(c.blocking ? "" : " (bonus)")")
        }
        for c in r.challenges {
            lines.append("  challenge \(c.detected ? "✓" : "✗") \(c.label)"
                         + (c.delay.map { String(format: " · %.0f ms", $0 * 1000) } ?? "")
                         + String(format: " · strength %.2f", c.strength))
        }
        info(lines.joined(separator: "\n"))
    }
}

#if DEBUG
/// Debug builds only: saves each scan's signals (per-frame colour averages, beat times and
/// challenge times — never images or audio) to Documents/sessions, so real scans can be replayed
/// on a Mac with `PULSAR_SESSIONS=<dir> swift test --filter Replay` to tune the thresholds.
enum SessionRecorder {
    static func save(mode: SecondMode, face: [RGBSample], second: SecondInput, events: [ChallengeEvent],
                     start: Double, end: Double, faceCoverage: Double, secondCoverage: Double,
                     faceRegions: [FaceRegions]? = nil, relief: [ReliefSample] = [], report: AnalysisReport) {
        func rows(_ s: [RGBSample]) -> [[Double]] { s.map { [$0.t, $0.r, $0.g, $0.b] } }
        var obj: [String: Any] = [
            "mode": mode.shortName.lowercased(), "start": start, "end": end,
            "faceCoverage": faceCoverage, "secondCoverage": secondCoverage,
            "face": rows(face), "isHuman": report.isHuman, "confidence": report.confidence,
            "device": deviceModel(),
        ]
        if let fr = faceRegions {
            // [t, r0,g0,b0, r1,g1,b1, r2,g2,b2, s0,s1,s2]; a missing region is three nulls
            obj["faceRegions"] = fr.map { f -> [Any] in
                var row: [Any] = [f.t]
                for i in 0..<3 {
                    if i < f.regions.count, let s = f.regions[i] { row += [s.r, s.g, s.b] } else { row += [NSNull(), NSNull(), NSNull()] }
                }
                for i in 0..<3 { row.append(i < f.skinFraction.count ? f.skinFraction[i] : 0) }
                return row
            }
        }
        if !relief.isEmpty { obj["relief"] = relief.map { [$0.t, $0.relief, $0.valid] } }
        switch second {
        case .samples(let s): obj["second"] = rows(s)
        case .beats(let b): obj["beats"] = b
        }
        obj["events"] = events.map { e -> [String: Any] in
            switch e.kind {
            case .torchBlink: return ["type": "torch", "t": e.t]
            case .screenFlash(let c): return ["type": "flash", "t": e.t, "color": "\(c)"]
            case .audioCode(let d, let r):
                return ["type": "audio", "t": e.t, "duration": d, "detected": r.detected, "delay": r.delay ?? NSNull(), "strength": r.strength]
            }
        }
        do {
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("sessions")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let f = DateFormatter()
            f.dateFormat = "yyyyMMdd-HHmmss"
            let url = dir.appendingPathComponent("\(f.string(from: Date()))-\(obj["mode"]!)-\(report.isHuman ? "pass" : "fail").json")
            try JSONSerialization.data(withJSONObject: obj).write(to: url)
            Log.info("session saved: \(url.lastPathComponent)")
        } catch {
            Log.error("session save failed: \(error)")
        }
    }

    private static func deviceModel() -> String {
        var s = utsname()
        uname(&s)
        return withUnsafeBytes(of: &s.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
#endif
