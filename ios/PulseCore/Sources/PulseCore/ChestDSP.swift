import Accelerate
import Foundation

/// Chest mode signal processing (port of ChestDsp.kt): heart sounds from the microphone,
/// seismocardiography from the accelerometer, and the random acoustic challenge code.
public enum ChestDSP {
    public static let sampleRate = 48_000
    /// Envelope output rate (Hz).
    public static let envFs = 100.0
    public static let toneDuration = 0.05
    public static let tones = 8
    public static let toneSamples = 2400 // 50 ms at 48 kHz
    public static let codeFreqs: [Double] = (0..<16).map { 4000 + Double($0) * 225 }

    public struct Accel: Sendable {
        public var t, x, y, z: Double
        public init(t: Double, x: Double, y: Double, z: Double) { self.t = t; self.x = x; self.y = y; self.z = z }
    }

    // MARK: - Envelopes

    /// Heart-sound envelope at 100 Hz from 48 kHz mono PCM:
    /// anti-alias 400 Hz → average-decimate to 1 kHz → band 25–140 Hz → energy → 8 Hz low-pass → √.
    public static func heartEnvelope(audio: [Float]) -> [Double] {
        let n = audio.count
        guard n >= sampleRate else { return [] }
        var lp1 = DSP.BiquadState(.lowpass(400, fs: 48_000))
        var lp2 = DSP.BiquadState(.lowpass(400, fs: 48_000))
        let m = n / 48
        var x1k = [Double](repeating: 0, count: m)
        var acc = 0.0
        var cnt = 0, j = 0
        for i in 0..<(m * 48) {
            acc += lp2.step(lp1.step(Double(audio[i]) * 32767))
            cnt += 1
            if cnt == 48 { x1k[j] = acc / 48; cnt = 0; j += 1; acc = 0 }
        }
        let band = DSP.filtfilt(x1k, stages: [.highpass(25, fs: 1000), .highpass(25, fs: 1000),
                                              .lowpass(140, fs: 1000), .lowpass(140, fs: 1000)], pad: 300)
        let energy = band.map { $0 * $0 }
        let sm = DSP.filtfilt(energy, stages: [.lowpass(8, fs: 1000), .lowpass(8, fs: 1000)], pad: 500)
        return (0..<(sm.count / 10)).map { max(0, sm[$0 * 10]).squareRoot() }
    }

    /// Seismocardiogram envelope at 100 Hz, n samples starting at t0. Each axis is resampled to 200 Hz,
    /// band-passed 4–40 Hz, the vector energy low-passed at 8 Hz, then √.
    public static func accelEnvelope(_ a: [Accel], t0: Double, n: Int) -> [Double] {
        guard a.count >= 200, n > 0 else { return [Double](repeating: 0, count: max(0, n)) }
        let fs = 200.0
        let m = Int(Double(n) / envFs * fs)
        func axis(_ key: KeyPath<Accel, Double>) -> [Double] {
            let raw = DSP.resample(a.map { ($0.t, $0[keyPath: key]) }, start: t0, n: m, fs: fs)
            return DSP.filtfilt(raw, stages: [.highpass(4, fs: fs), .highpass(4, fs: fs),
                                              .lowpass(40, fs: fs), .lowpass(40, fs: fs)], pad: 200)
        }
        let ax = axis(\.x), ay = axis(\.y), az = axis(\.z)
        var e = [Double](repeating: 0, count: m)
        for i in 0..<m { e[i] = ax[i] * ax[i] + ay[i] * ay[i] + az[i] * az[i] }
        let sm = DSP.filtfilt(e, stages: [.lowpass(8, fs: fs), .lowpass(8, fs: fs)], pad: 200)
        return (0..<n).map { i in
            let k = min(m - 1, max(0, Int(Double(i) * fs / envFs)))
            return max(0, sm[k]).squareRoot()
        }
    }

    /// Packs both envelopes as samples for the analyzer (R = mic, G = accelerometer).
    public static func chestSamples(audio: [Float], audioT0: Double, accel: [Accel]) -> [RGBSample] {
        let env = heartEnvelope(audio: audio)
        guard !env.isEmpty, audioT0.isFinite else { return [] }
        let acc = accelEnvelope(accel.filter { $0.t >= audioT0 - 0.5 }, t0: audioT0, n: env.count)
        return env.indices.map { RGBSample(t: audioT0 + Double($0) / envFs, r: env[$0], g: acc[$0], b: 0) }
    }

    // MARK: - Random acoustic code

    public struct SoundCode: Sendable, Equatable {
        public var freqIdx: [Int]
        public var starts: [Double]
        public var duration: Double { (starts.last ?? 0) + toneDuration }
        public var label: String {
            freqIdx.map { String(format: "%.1f", codeFreqs[$0] / 1000) }.joined(separator: "-") + " kHz"
        }
    }

    public static func randomCode<G: RandomNumberGenerator>(using rng: inout G) -> SoundCode {
        var idx = (0..<tones).map { _ in Int.random(in: 0..<codeFreqs.count, using: &rng) }
        for i in 1..<tones {
            while idx[i] == idx[i - 1] { idx[i] = Int.random(in: 0..<codeFreqs.count, using: &rng) }
        }
        var starts = [Double](repeating: 0, count: tones)
        for i in 1..<tones {
            starts[i] = starts[i - 1] + toneDuration + 0.02 + Double.random(in: 0..<0.08, using: &rng)
        }
        return SoundCode(freqIdx: idx, starts: starts)
    }

    /// Mono float PCM at 48 kHz, 5 ms linear fades on each 50 ms tone.
    public static func waveform(_ code: SoundCode, amp: Double = 0.7) -> [Float] {
        let sr = Double(sampleRate)
        let n = Int((code.duration + 0.02) * sr)
        var out = [Float](repeating: 0, count: n)
        for i in 0..<tones {
            let f = codeFreqs[code.freqIdx[i]]
            let s0 = Int(code.starts[i] * sr)
            for k in 0..<toneSamples where s0 + k < n {
                let g = min(1, Double(min(k, toneSamples - 1 - k)) / 240)
                out[s0 + k] = Float(amp * g * sin(2 * Double.pi * f * Double(k) / sr))
            }
        }
        return out
    }

    public struct CodeDetection: Sendable {
        public var detected: Bool
        /// Host-clock time where the code was found in the recording.
        public var time: Double?
        public var score: Double
        public var tonesOk: Int
        public var decoyScore: Double
    }

    /// Searches the recording between `from` and `to` (host-clock seconds) for the code.
    /// Score = 5th-largest of the 8 tone-to-background ratios at the best offset; it must beat 4,
    /// with ≥ 6 tones at ratio ≥ 3, and be at least twice the best score of 6 random decoy codes.
    public static func detectCode(audio: [Float], audioT0: Double, code: SoundCode, from: Double, to: Double) -> CodeDetection {
        let sr = Double(sampleRate)
        let win = toneSamples, hop = 48
        let i0 = max(0, Int((from - audioT0) * sr))
        let i1 = min(audio.count - Int((code.duration + 0.01) * sr), Int((to - audioT0) * sr))
        let none = CodeDetection(detected: false, time: nil, score: 0, tonesOk: 0, decoyScore: 0)
        guard i1 > i0 else { return none }
        let spanEnd = min(audio.count, i1 + Int((code.duration + 0.06) * sr))
        let frames = (spanEnd - i0 - win) / hop
        guard frames > 0 else { return none }

        // Hann-windowed quadrature references for the 16 code frequencies.
        let hann = (0..<win).map { 0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(win - 1)) }
        let nf = codeFreqs.count
        var cosT = [[Float]](), sinT = [[Float]]()
        for f in codeFreqs {
            cosT.append((0..<win).map { Float(hann[$0] * cos(2 * Double.pi * f * Double($0) / sr)) })
            sinT.append((0..<win).map { Float(hann[$0] * sin(2 * Double.pi * f * Double($0) / sr)) })
        }
        var mag = [[Double]](repeating: [Double](repeating: 0, count: frames), count: nf)
        audio.withUnsafeBufferPointer { ap in
            for fr in 0..<frames {
                let base = ap.baseAddress! + i0 + fr * hop
                for f in 0..<nf {
                    var re: Float = 0, im: Float = 0
                    cosT[f].withUnsafeBufferPointer { vDSP_dotpr(base, 1, $0.baseAddress!, 1, &re, vDSP_Length(win)) }
                    sinT[f].withUnsafeBufferPointer { vDSP_dotpr(base, 1, $0.baseAddress!, 1, &im, vDSP_Length(win)) }
                    mag[f][fr] = Double((re * re + im * im).squareRoot())
                }
            }
        }
        var meanMag = [Double](repeating: 0, count: frames)
        for fr in 0..<frames {
            var a = 0.0
            for f in 0..<nf { a += mag[f][fr] }
            meanMag[fr] = a / Double(nf) + 1e-9
        }
        let maxTau = (i1 - i0) / hop
        func best(_ c: SoundCode) -> (score: Double, ok: Int, tau: Int) {
            let off = c.starts.map { Int(($0 * 1000).rounded()) }
            var bestS = 0.0, bestOk = 0, bestTau = 0
            var r = [Double](repeating: 0, count: tones)
            for tau in 0...maxTau {
                var ok = 0
                for i in 0..<tones {
                    let fr = off[i] + tau
                    if fr >= frames { r[i] = 0 } else {
                        r[i] = mag[c.freqIdx[i]][fr] / meanMag[fr]
                        if r[i] >= 3 { ok += 1 }
                    }
                }
                let s = r.sorted()[4]
                if s > bestS { bestS = s; bestOk = ok; bestTau = tau }
            }
            return (bestS, bestOk, bestTau)
        }
        let (score, ok, tau) = best(code)
        var rng = SplitMix64(seed: 12345)
        var decoy = 0.0
        for _ in 0..<6 { decoy = max(decoy, best(randomCode(using: &rng)).score) }
        let detected = score >= 4 && ok >= 6 && score >= 2 * decoy
        return CodeDetection(detected: detected, time: audioT0 + Double(i0 + tau * hop) / sr,
                             score: score, tonesOk: ok, decoyScore: decoy)
    }
}
