import Foundation
@testable import PulseCore

/// Synthetic physiology for tests: beat trains with heart-rate variability, PPG-like pulse shapes,
/// skin colour with the rPPG pulse signature, a fingertip under the torch, flashes and torch blinks.
struct Synth {
    var rng: SplitMix64

    init(seed: UInt64) { rng = SplitMix64(seed: seed) }

    mutating func gauss() -> Double {
        let u1 = max(1e-12, Double.random(in: 0..<1, using: &rng)), u2 = Double.random(in: 0..<1, using: &rng)
        return (-2 * log(u1)).squareRoot() * cos(2 * Double.pi * u2)
    }

    /// Beat times from t0 to t1 with mean rate `bpm` and a slow random walk on the interval (HRV).
    mutating func beats(bpm: Double, from t0: Double, to t1: Double, hrv: Double = 0.03) -> [Double] {
        var out: [Double] = []
        var t = t0 + Double.random(in: 0..<0.5, using: &rng)
        var dev = 0.0
        let base = 60 / bpm
        while t < t1 {
            out.append(t)
            dev = 0.8 * dev + hrv * gauss()
            t += max(0.3, base + dev)
        }
        return out
    }

    /// PPG-like blood volume at time t (0…~1.4): systolic peak + dicrotic wave after each beat.
    static func pulse(_ t: Double, beats: [Double], delay: Double) -> Double {
        var v = 0.0
        for b in beats {
            let d = t - (b + delay)
            if d < -0.5 || d > 1.2 { continue }
            v += exp(-0.5 * pow((d - 0.12) / 0.07, 2)) + 0.4 * exp(-0.5 * pow((d - 0.42) / 0.09, 2))
        }
        return v
    }

    /// Frame times at ~30 fps with jitter.
    mutating func frames(from t0: Double, to t1: Double, fps: Double = 30) -> [Double] {
        var out: [Double] = []
        var t = t0
        while t < t1 {
            out.append(t + 0.002 * gauss())
            t += 1 / fps
        }
        return out
    }

    struct FlashAt { var t: Double; var color: FlashColor }

    /// Face colour: skin (R>G>B), pulse along the rPPG skin direction, illumination drift, sensor noise,
    /// and (if flashes are given) the reflection of the screen colour.
    mutating func face(times: [Double], beats: [Double]?, flashes: [FlashAt], pulseAmp: Double = 0.004,
                       noise: Double = 0.08, respond: Bool = true) -> [RGBSample] {
        var drift = 0.0
        return times.map { t in
            drift = 0.995 * drift + 0.02 * gauss()
            let p = beats.map { Synth.pulse(t, beats: $0, delay: 0) } ?? 0
            let light = 1 + 0.01 * drift
            var r = 150 * light * (1 - pulseAmp * 0.33 * p)
            var g = 105 * light * (1 - pulseAmp * 0.77 * p)
            var b = 85 * light * (1 - pulseAmp * 0.53 * p)
            if respond {
                for f in flashes where t >= f.t + 0.06 && t <= f.t + 0.46 {
                    let (fr, fg, fb) = f.color.rgb
                    r += 8 * fr; g += 8 * fg; b += 8 * fb
                }
            }
            return RGBSample(t: t, r: r + noise * gauss(), g: g + noise * gauss(), b: b + noise * gauss())
        }
    }

    /// Fingertip under the torch: strongly red, ~1 % pulsatile, torch blinks dim it for 300 ms.
    mutating func finger(times: [Double], beats: [Double], ptt: Double, torchOff: [Double]) -> [RGBSample] {
        times.map { t in
            let p = Synth.pulse(t, beats: beats, delay: ptt)
            var lvl = 1.0
            // real 14 Plus scans: the fingertip goes black with the torch off (48/48 blinks dropped 95–100 %)
            for b in torchOff where t >= b + 0.08 && t <= b + 0.38 { lvl = 0.03 }
            let r = lvl * 210 * (1 - 0.01 * p) + 0.3 * gauss()
            let g = lvl * 35 * (1 - 0.006 * p) + 0.3 * gauss()
            let bb = lvl * 20 + 0.3 * gauss()
            return RGBSample(t: t, r: r, g: g, b: bb)
        }
    }
    // MARK: - Multi-region face

    /// A short head-motion / shading burst: Hann-windowed oscillation at `freq` Hz.
    struct Burst { var t: Double; var dur: Double; var freq: Double; var phase: Double; var gain: [Double] }

    /// A region that is not usable (hair, hand, turned away) from t for dur seconds.
    struct Dropout { var region: Int; var t: Double; var dur: Double }

    /// Random artefacts for a session [t0, t1]: head-motion bursts that hit the three regions with
    /// different strength (turning the head shades one cheek much more than the forehead) and
    /// region dropouts.
    mutating func artefacts(from t0: Double, to t1: Double, bursts nb: Int = 3, dropouts nd: Int = 2)
        -> (bursts: [Burst], dropouts: [Dropout]) {
        var bs: [Burst] = [], ds: [Dropout] = []
        for _ in 0..<nb {
            let hit = Int.random(in: 0..<3, using: &rng)
            let gain = (0..<3).map { $0 == hit ? 1.0 : Double.random(in: 0.1...0.4, using: &rng) }
            bs.append(Burst(t: Double.random(in: t0...(t1 - 1.5), using: &rng), dur: Double.random(in: 0.6...1.6, using: &rng),
                            freq: Double.random(in: 0.8...2.5, using: &rng), phase: Double.random(in: 0..<6.28, using: &rng),
                            gain: gain))
        }
        for _ in 0..<nd {
            ds.append(Dropout(region: Int.random(in: 0..<3, using: &rng), t: Double.random(in: t0...(t1 - 1), using: &rng),
                              dur: Double.random(in: 0.3...1.0, using: &rng)))
        }
        return (bs, ds)
    }

    /// Face split into forehead, left cheek, right cheek, plus the plain whole-face mean the capture
    /// layer would deliver for the same frames (the pixel-weighted mean of the regions that are
    /// visible). Each region holds a fraction `area[i]` of the skin pixels, so its sensor noise is
    /// noise/√area[i]; the plain mean therefore has exactly `noise`, as in `face(...)`.
    /// Regions differ in base colour, pulse strength and (with `signatureJitter`) in the colour
    /// direction of the pulse, so methods cannot rely on the exact textbook signature.
    /// Motion bursts change the brightness of a region (shading), add a white specular glint with
    /// its own timing, and shift the colour slightly off the skin tone (coloured ambient light).
    mutating func faceRegions(times: [Double], beats: [Double]?, flashes: [FlashAt], pulseAmp: Double = 0.004,
                              noise: Double = 0.08, respond: Bool = true,
                              bursts: [Burst] = [], dropouts: [Dropout] = [], motionAmp: Double = 0.03,
                              signatureJitter: Double = 0.04)
        -> (plain: [RGBSample], regions: [FaceRegions]) {
        let base: [(Double, Double, Double)] = [(155, 110, 90), (150, 102, 83), (146, 103, 85)]
        let area = [0.4, 0.3, 0.3]
        let amp = [1.0, 1.1, 0.8]
        let sig: [(Double, Double, Double)] = (0..<3).map { _ in
            (0.33 + signatureJitter * gauss(), 0.77 + signatureJitter * gauss(), 0.53 + signatureJitter * gauss())
        }
        var drift = 0.0
        var local = [0.0, 0.0, 0.0]
        var plain: [RGBSample] = [], out: [FaceRegions] = []
        for t in times {
            drift = 0.995 * drift + 0.02 * gauss()
            let p = beats.map { Synth.pulse(t, beats: $0, delay: 0) } ?? 0
            var regs: [RGBSample?] = [], skin: [Double] = []
            var sr = 0.0, sg = 0.0, sb = 0.0, sw = 0.0
            for i in 0..<3 {
                local[i] = 0.99 * local[i] + 0.01 * gauss()
                var m = 0.0, spec = 0.0
                for bu in bursts where t >= bu.t && t <= bu.t + bu.dur {
                    let u = (t - bu.t) / bu.dur
                    let env = bu.gain[i] * motionAmp * sin(Double.pi * u)
                    m += env * sin(2 * Double.pi * bu.freq * (t - bu.t) + bu.phase)
                    spec += env * max(0, sin(2 * Double.pi * 0.7 * bu.freq * (t - bu.t) + 2 * bu.phase))
                }
                let light = 1 + 0.01 * drift + 0.005 * local[i] + m
                let a = pulseAmp * amp[i]
                var r = base[i].0 * light * (1 - a * sig[i].0 * p) + 300 * spec + 60 * m
                var g = base[i].1 * light * (1 - a * sig[i].1 * p) + 300 * spec - 30 * m
                var b = base[i].2 * light * (1 - a * sig[i].2 * p) + 300 * spec + 12 * m
                if respond {
                    for f in flashes where t >= f.t + 0.06 && t <= f.t + 0.46 {
                        let (fr, fg, fb) = f.color.rgb
                        r += 8 * fr; g += 8 * fg; b += 8 * fb
                    }
                }
                let sd = noise / area[i].squareRoot()
                r += sd * gauss(); g += sd * gauss(); b += sd * gauss()
                if dropouts.contains(where: { $0.region == i && t >= $0.t && t <= $0.t + $0.dur }) {
                    regs.append(nil); skin.append(0.1)
                } else {
                    regs.append(RGBSample(t: t, r: r, g: g, b: b)); skin.append(0.9)
                    sr += area[i] * r; sg += area[i] * g; sb += area[i] * b; sw += area[i]
                }
            }
            out.append(FaceRegions(t: t, regions: regs, skinFraction: skin))
            if sw > 0 { plain.append(RGBSample(t: t, r: sr / sw, g: sg / sw, b: sb / sw)) }
        }
        return (plain, out)
    }
}
