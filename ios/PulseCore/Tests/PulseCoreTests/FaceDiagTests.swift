import XCTest
@testable import PulseCore

/// Diagnostic for real sessions: which face projection / region recovers the contact heart rate?
/// Skipped unless `PULSAR_SESSIONS` is set (same files as ReplayTests).
final class FaceDiagTests: XCTestCase {
    func testFaceMethods() throws {
        guard let dir = ProcessInfo.processInfo.environment["PULSAR_SESSIONS"] else { throw XCTSkip("set PULSAR_SESSIONS") }
        let url = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        let files = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        for f in files {
            let s = try ReplayTests.load(f)
            let n = Int((s.end - s.start) * DSP.fs)
            func grid(_ x: [RGBSample]) -> (r: [Double], g: [Double], b: [Double]) {
                var ch = [\RGBSample.r, \RGBSample.g, \RGBSample.b].map { k in DSP.resample(x.map { ($0.t, $0[keyPath: k]) }, start: s.start, n: n) }
                for e in s.events {
                    let (a, b): (Double, Double)
                    switch e.kind { case .torchBlink: (a, b) = (e.t - 0.1, e.t + 1.5); default: (a, b) = (e.t - 0.1, e.t + 1.2) }
                    for i in 0..<3 { DSP.maskInterval(&ch[i], from: a - s.start, to: b - s.start) }
                }
                return (ch[0], ch[1], ch[2])
            }
            func peaks(_ x: [Double]) -> String {
                let sp = DSP.spectrum(DSP.bandpass(x), fTop: 4)
                var idx = Array(1..<(sp.power.count - 1)).filter { sp.power[$0] > sp.power[$0 - 1] && sp.power[$0] >= sp.power[$0 + 1] && sp.freqs[$0] >= 0.7 && sp.freqs[$0] <= 3.5 }
                idx.sort { sp.power[$0] > sp.power[$1] }
                let top = sp.power[idx.first ?? 0]
                return idx.prefix(5).map { String(format: "%.0f(%.2f)", sp.freqs[$0] * 60, sp.power[$0] / top) }.joined(separator: " ")
            }
            print("\n=== \(f.lastPathComponent)")
            if case .samples(let sec) = s.second {
                let c = grid(sec)
                let fr = DSP.pulseRate(DSP.bandpass(c.r))
                let fg = DSP.pulseRate(DSP.bandpass(c.g))
                print(String(format: "finger: red %.1f bpm (%.1f dB) · green %.1f bpm (%.1f dB)", fr.bpm, fr.snr, fg.bpm, fg.snr))
                print("         finger peaks: " + peaks(c.r.map { -$0 }))
            }
            var series: [(String, [RGBSample])] = [("whole", s.face)]
            if let regs = s.regions {
                for (i, name) in ["forehead", "cheekL", "cheekR"].enumerated() {
                    series.append((name, regs.compactMap { r in i < r.regions.count ? r.regions[i].map { RGBSample(t: r.t, r: $0.r, g: $0.g, b: $0.b) } : nil }))
                }
            }
            for (name, x) in series where x.count > 100 {
                let c = grid(x)
                let mr = DSP.mean(c.r), mg = DSP.mean(c.g), mb = DSP.mean(c.b)
                let methods: [(String, [Double])] = [
                    ("green", c.g.map { -$0 / mg }),
                    ("G-R", zip(c.g, c.r).map { -($0 / mg) + $1 / mr }),
                    ("POS", DSP.pos(r: c.r, g: c.g, b: c.b)),
                    ("PBV", DSP.pbv(r: c.r, g: c.g, b: c.b)),
                    ("CHROM", chrom(c.r, c.g, c.b)),
                ]
                var line = String(format: "%-8@ mean RGB %.0f/%.0f/%.0f ·", name as NSString, mr, mg, mb)
                for (m, sig) in methods {
                    let pr = DSP.pulseRate(DSP.bandpass(sig))
                    line += String(format: " %@ %.0f bpm %.1f dB ·", m, pr.bpm, pr.snr)
                }
                print(line)
                print("         PBV peaks bpm(rel): " + peaks(methods[3].1) + " · green: " + peaks(methods[0].1))
            }
        }
    }

    /// CHROM (de Haan 2013) over the whole series with a global alpha after band-pass.
    private func chrom(_ r: [Double], _ g: [Double], _ b: [Double]) -> [Double] {
        let mr = DSP.mean(r), mg = DSP.mean(g), mb = DSP.mean(b)
        let x = zip(r, g).map { 3 * $0 / mr - 2 * $1 / mg }
        let y = (0..<r.count).map { 1.5 * r[$0] / mr + g[$0] / mg - 1.5 * b[$0] / mb }
        let xf = DSP.bandpass(x), yf = DSP.bandpass(y)
        let a = DSP.stdev(xf) / max(1e-9, DSP.stdev(yf))
        return zip(xf, yf).map { $0 - a * $1 }
    }
}
