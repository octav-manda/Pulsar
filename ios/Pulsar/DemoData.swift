#if DEBUG
import Foundation
import PulseCore

/// Debug only: `-demoResult` (or `-demoReject`) as a launch argument shows the result screen
/// computed from synthetic signals, to check the UI in the simulator (which has no cameras).
enum DemoData {
    static func report(human: Bool) -> AnalysisReport {
        var rng = SplitMix64(seed: 42)
        func gauss() -> Double {
            let u1 = max(1e-12, Double.random(in: 0..<1, using: &rng)), u2 = Double.random(in: 0..<1, using: &rng)
            return (-2 * log(u1)).squareRoot() * cos(2 * Double.pi * u2)
        }
        var beats: [Double] = []
        var t = 0.0, dev = 0.0
        while t < 27 { beats.append(t); dev = 0.8 * dev + 0.03 * gauss(); t += 0.85 + dev }
        func pulse(_ t: Double, _ d: Double) -> Double {
            beats.reduce(0) { v, b in
                let x = t - (b + d)
                return x < -0.5 || x > 1.2 ? v : v + exp(-0.5 * pow((x - 0.12) / 0.07, 2)) + 0.4 * exp(-0.5 * pow((x - 0.42) / 0.09, 2))
            }
        }
        let times = stride(from: 0.0, to: 24.5, by: 1 / 30.0).map { $0 }
        let flashes: [(Double, FlashColor)] = [(6.2, .magenta), (13.1, .yellow), (19.4, .cyan)]
        let face = times.map { t -> RGBSample in
            let p = human ? pulse(t, 0) : 0
            var r = 150 * (1 - 0.004 * 0.33 * p), g = 105 * (1 - 0.004 * 0.77 * p), b = 85 * (1 - 0.004 * 0.53 * p)
            for (ft, c) in flashes where human && t >= ft + 0.06 && t <= ft + 0.46 {
                r += 8 * c.rgb.0; g += 8 * c.rgb.1; b += 8 * c.rgb.2
            }
            return RGBSample(t: t, r: r + 0.06 * gauss(), g: g + 0.06 * gauss(), b: b + 0.06 * gauss())
        }
        let finger = times.map { t -> RGBSample in
            var l = 1.0
            for tb in [9.7, 16.3] where t >= tb + 0.08 && t <= tb + 0.38 { l = 0.03 } // a real fingertip goes black
            return RGBSample(t: t, r: l * 210 * (1 - 0.01 * pulse(t, 0.12)) + 0.3 * gauss(), g: l * 35 + 0.3 * gauss(), b: l * 20)
        }
        var ev = flashes.map { ChallengeEvent(kind: .screenFlash($0.1), t: $0.0) }
        ev += [9.7, 16.3].map { ChallengeEvent(kind: .torchBlink, t: $0) }
        return PulseAnalyzer.analyze(face: face, second: .samples(finger), events: ev.sorted { $0.t < $1.t },
                                     start: 1, end: 24, faceCoverage: 1, secondCoverage: 1, thresholds: .finger, mode: .finger)
    }
}
#endif
