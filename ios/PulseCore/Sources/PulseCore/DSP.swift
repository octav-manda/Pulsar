import Foundation

/// Signal-processing primitives. A line-by-line port of PulseAnalyzer.kt from the Android app
/// (PULSAR v5), checked against the compiled bytecode where the decompiler was ambiguous.
public enum DSP {
    public static let fs = 30.0
    public static let bandLo = 0.7
    public static let bandHi = 3.5

    // MARK: - Statistics

    public static func mean(_ x: [Double]) -> Double {
        x.isEmpty ? 0 : x.reduce(0, +) / Double(x.count)
    }

    /// Sample standard deviation (n − 1), 0 for fewer than two values.
    public static func stdev(_ x: [Double]) -> Double {
        guard x.count >= 2 else { return 0 }
        let m = mean(x)
        var s = 0.0
        for v in x { s += (v - m) * (v - m) }
        return (s / Double(x.count - 1)).squareRoot()
    }

    public static func median(_ x: [Double]) -> Double {
        guard !x.isEmpty else { return 0 }
        let s = x.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    public static func zscore(_ x: [Double]) -> [Double] {
        let m = mean(x), s = stdev(x)
        guard s > 1e-12 else { return [Double](repeating: 0, count: x.count) }
        return x.map { ($0 - m) / s }
    }

    public static func pearson(_ x: [Double], _ y: [Double]) -> Double {
        guard x.count == y.count, x.count > 2 else { return 0 }
        let mx = mean(x), my = mean(y)
        var sxy = 0.0, sxx = 0.0, syy = 0.0
        for i in 0..<x.count {
            let dx = x[i] - mx, dy = y[i] - my
            sxy += dx * dy; sxx += dx * dx; syy += dy * dy
        }
        let d = (sxx * syy).squareRoot()
        return d > 1e-12 ? sxy / d : 0
    }

    public static func sat(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
        min(1, max(0, (v - lo) / (hi - lo)))
    }

    // MARK: - Resampling / masking

    /// Linear interpolation of irregular (t, v) points onto a uniform grid start + i/fs.
    public static func resample(_ pts: [(t: Double, v: Double)], start: Double, n: Int, fs: Double = DSP.fs) -> [Double] {
        var out = [Double](repeating: 0, count: max(0, n))
        guard !pts.isEmpty, n > 0 else { return out }
        let p = pts.sorted { $0.t < $1.t }
        var j = 0
        for i in 0..<n {
            let t = start + Double(i) / fs
            while j + 1 < p.count && p[j + 1].t < t { j += 1 }
            if t <= p[0].t {
                out[i] = p[0].v
            } else if j + 1 >= p.count {
                out[i] = p[p.count - 1].v
            } else {
                let (t0, v0) = p[j], (t1, v1) = p[j + 1]
                let a = t1 > t0 ? (t - t0) / (t1 - t0) : 0
                out[i] = v0 + (v1 - v0) * a
            }
        }
        return out
    }

    /// Replaces x[a…b] (seconds from the start of the grid) by a straight line between its neighbours,
    /// so a challenge artefact (flash, torch off, beep) cannot leak into the pulse estimate.
    public static func maskInterval(_ x: inout [Double], from a: Double, to b: Double, fs: Double = DSP.fs) {
        let n = x.count
        guard n > 0 else { return }
        let i0 = max(0, Int((a * fs).rounded(.down)))
        let i1 = min(n - 1, Int((b * fs).rounded(.up)))
        guard i0 < n, i1 >= 0, i0 <= i1 else { return }
        let left: Double = i0 > 0 ? x[i0 - 1] : (i1 + 1 < n ? x[i1 + 1] : 0)
        let right: Double = i1 + 1 < n ? x[i1 + 1] : left
        let span = Double(i1 - i0 + 2)
        for i in i0...i1 {
            x[i] = left + Double(i - i0 + 1) / span * (right - left)
        }
    }

    /// Index range [i0, i1] of a masked interval given in seconds from the grid start.
    public static func gapRange(from a: Double, to b: Double, n: Int, fs: Double = DSP.fs) -> ClosedRange<Int>? {
        let i0 = max(0, Int((a * fs).rounded(.down)))
        let i1 = min(n - 1, Int((b * fs).rounded(.up)))
        return (i0 < n && i1 >= 0 && i0 <= i1) ? i0...i1 : nil
    }

    /// Fills gaps with a periodic continuation of the pulse instead of a straight line: a crossfade of
    /// the signal one beat period earlier and one period later (applied recursively for gaps longer
    /// than a period). A straight line over two 1.6 s gaps throws away ~14 % of the record and smears
    /// the spectral peak — enough to push real people under the SNR gate (fix vs. Android).
    public static func fillGapsPeriodic(_ x: inout [Double], gaps: [ClosedRange<Int>], period p: Int) {
        let n = x.count
        guard p >= 3, n > 2 * p else { return }
        var inGap = [Bool](repeating: false, count: n)
        for g in gaps { for i in g { inGap[i] = true } }
        for g in gaps {
            var fwd = [Double?](repeating: nil, count: g.count)
            var bwd = [Double?](repeating: nil, count: g.count)
            for i in g {
                let j = i - p
                guard j >= 0 else { continue }
                if g.contains(j) { fwd[i - g.lowerBound] = fwd[j - g.lowerBound] }
                else if !inGap[j] { fwd[i - g.lowerBound] = x[j] }
            }
            for i in g.reversed() {
                let j = i + p
                guard j < n else { continue }
                if g.contains(j) { bwd[i - g.lowerBound] = bwd[j - g.lowerBound] }
                else if !inGap[j] { bwd[i - g.lowerBound] = x[j] }
            }
            let len = Double(g.count + 1)
            for i in g {
                let k = i - g.lowerBound
                let w = Double(k + 1) / len
                switch (fwd[k], bwd[k]) {
                case let (f?, b?): x[i] = (1 - w) * f + w * b
                case let (f?, nil): x[i] = f
                case let (nil, b?): x[i] = b
                default: break // keep the straight-line fill
                }
            }
        }
    }

    // MARK: - POS (Wang et al. 2017), identical to rPPG-Toolbox POS_WANG

    public static func pos(r: [Double], g: [Double], b: [Double], fs: Double = DSP.fs) -> [Double] {
        let n = r.count
        let l = Int((1.6 * fs).rounded())
        var h = [Double](repeating: 0, count: n)
        guard n > l else { return h }
        var s1 = [Double](repeating: 0, count: l)
        var s2 = [Double](repeating: 0, count: l)
        for st in 0...(n - l) {
            var mr = 0.0, mg = 0.0, mb = 0.0
            for k in 0..<l { mr += r[st + k]; mg += g[st + k]; mb += b[st + k] }
            mr /= Double(l); mg /= Double(l); mb /= Double(l)
            guard mr > 1e-9, mg > 1e-9, mb > 1e-9 else { continue }
            for k in 0..<l {
                let cr = r[st + k] / mr, cg = g[st + k] / mg, cb = b[st + k] / mb
                s1[k] = cg - cb
                s2[k] = cg + cb - 2 * cr
            }
            let sd2 = stdev(s2)
            let alpha = sd2 > 1e-12 ? stdev(s1) / sd2 : 0
            var m = 0.0
            var hk = [Double](repeating: 0, count: l)
            for k in 0..<l { hk[k] = s1[k] + alpha * s2[k]; m += hk[k] }
            m /= Double(l)
            for k in 0..<l { h[st + k] += hk[k] - m }
        }
        return h
    }

    // MARK: - Filters

    public struct Biquad: Sendable {
        public var b0, b1, b2, a1, a2: Double

        public static func lowpass(_ fc: Double, fs: Double, q: Double = 1 / 2.0.squareRoot()) -> Biquad {
            make(low: true, fc: fc, fs: fs, q: q)
        }

        public static func highpass(_ fc: Double, fs: Double, q: Double = 1 / 2.0.squareRoot()) -> Biquad {
            make(low: false, fc: fc, fs: fs, q: q)
        }

        static func make(low: Bool, fc: Double, fs: Double, q: Double) -> Biquad {
            let w0 = 2 * Double.pi * fc / fs
            let c = cos(w0)
            let al = sin(w0) / (2 * q)
            let a0 = 1 + al
            if low {
                return Biquad(b0: (1 - c) / 2 / a0, b1: (1 - c) / a0, b2: (1 - c) / 2 / a0, a1: -2 * c / a0, a2: (1 - al) / a0)
            }
            return Biquad(b0: (1 + c) / 2 / a0, b1: -(1 + c) / a0, b2: (1 + c) / 2 / a0, a1: -2 * c / a0, a2: (1 - al) / a0)
        }

        /// Runs the filter from a zero state.
        public func run(_ x: [Double]) -> [Double] {
            var y = [Double](repeating: 0, count: x.count)
            var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
            for i in 0..<x.count {
                let v = b0 * x[i] + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
                x2 = x1; x1 = x[i]; y2 = y1; y1 = v
                y[i] = v
            }
            return y
        }
    }

    /// Stateful biquad (for streaming use, e.g. the anti-alias filter before decimation).
    public struct BiquadState {
        public var f: Biquad
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        public init(_ f: Biquad) { self.f = f }
        public mutating func step(_ x: Double) -> Double {
            let y = f.b0 * x + f.b1 * x1 + f.b2 * x2 - f.a1 * y1 - f.a2 * y2
            x2 = x1; x1 = x; y2 = y1; y1 = y
            return y
        }
    }

    /// Zero-phase filtering with odd-reflection padding (like scipy.signal.filtfilt).
    public static func filtfilt(_ x: [Double], stages: [Biquad], pad padLen: Int) -> [Double] {
        let n = x.count
        guard n >= 4 else { return x }
        let pad = min(padLen, n - 1)
        var ext = [Double](repeating: 0, count: n + 2 * pad)
        for k in 0..<pad { ext[k] = 2 * x[0] - x[pad - k] }
        for i in 0..<n { ext[pad + i] = x[i] }
        if pad >= 1 {
            for k in 1...pad { ext[pad + n - 1 + k] = 2 * x[n - 1] - x[n - 1 - k] }
        }
        var y = ext
        for s in stages { y = s.run(y) }
        y.reverse()
        for s in stages { y = s.run(y) }
        y.reverse()
        return Array(y[pad..<(pad + n)])
    }

    /// Q of the two biquad sections of a 4th-order Butterworth filter.
    static let butterworth4Q = (0.5412, 1.3066)

    /// 4th-order zero-phase Butterworth band-pass (two HP + two LP biquads, run forward and backward).
    /// Fix: the sections now have the Butterworth Q values (0.54 and 1.31). Two identical Q = 0.707
    /// sections (Android) droop early: run forward and backward they took −7 dB off a 50 bpm pulse
    /// (−10 dB at 45 bpm) instead of −2 dB, which failed most people with a low resting heart rate.
    public static func bandpass(_ input: [Double], lo: Double = bandLo, hi: Double = bandHi, fs: Double = DSP.fs) -> [Double] {
        let n = input.count
        guard n > 8 else { return input }
        let m = mean(input)
        let x = input.map { $0 - m }
        let (q1, q2) = butterworth4Q
        let stages = [Biquad.highpass(lo, fs: fs, q: q1), .highpass(lo, fs: fs, q: q2),
                      .lowpass(hi, fs: fs, q: q1), .lowpass(hi, fs: fs, q: q2)]
        return filtfilt(x, stages: stages, pad: min(n - 1, 90))
    }

    // MARK: - Spectrum

    /// Power spectrum of a Hann-windowed signal on a 0.005 Hz grid from 0.6 Hz to `fTop`.
    public struct Spectrum: Sendable {
        public static let f0Grid = 0.6
        public static let step = 0.005
        public var freqs: [Double]
        public var power: [Double]

        func pAt(_ fq: Double) -> Double {
            let k = Int(((fq - Spectrum.f0Grid) / Spectrum.step).rounded())
            return (k >= 0 && k < power.count) ? power[k] : 0
        }

        func score(_ k: Int, harmonic: Bool) -> Double {
            harmonic ? power[k] + pAt(2 * freqs[k]) : power[k]
        }

        /// Index of the best-scoring bin with lo ≤ f ≤ hi.
        public func peak(lo: Double, hi: Double, harmonic: Bool) -> Int? {
            var best: Int?
            var bestP = -1.0
            for k in freqs.indices where freqs[k] >= lo && freqs[k] <= hi {
                let sc = score(k, harmonic: harmonic)
                if sc > bestP { bestP = sc; best = k }
            }
            return best
        }

        /// SNR in dB of the peak at bin k: power within ±hw of f0 and ±2hw of 2·f0 vs. the rest up to 4 Hz.
        public func snr(at k: Int, hrvTolerant: Bool) -> Double {
            let f0 = freqs[k]
            let hw = hrvTolerant ? 0.1 + 0.06 * f0 : 0.1
            var sig = 0.0, noise = 0.0
            for i in freqs.indices where freqs[i] <= 4.0 {
                if abs(freqs[i] - f0) <= hw || abs(freqs[i] - 2 * f0) <= 2 * hw { sig += power[i] } else { noise += power[i] }
            }
            return noise > 0 ? 10 * log10(sig / noise) : 99
        }
    }

    public static func spectrum(_ x: [Double], fTop: Double, fs: Double = DSP.fs) -> Spectrum {
        let n = x.count
        var w = [Double](repeating: 0, count: n)
        for i in 0..<n { w[i] = x[i] * (0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(max(1, n - 1)))) }
        let bins = Int(((fTop - Spectrum.f0Grid) / Spectrum.step + 1e-9).rounded(.down)) + 1
        var freqs = [Double](repeating: 0, count: bins)
        var power = [Double](repeating: 0, count: bins)
        for k in 0..<bins {
            let f = Spectrum.f0Grid + Double(k) * Spectrum.step
            let wv = 2 * Double.pi * f / fs
            let cr = cos(wv), ci = sin(wv)
            var pr = 1.0, pi = 0.0, re = 0.0, im = 0.0
            for i in 0..<n {
                re += w[i] * pr
                im -= w[i] * pi
                let npr = pr * cr - pi * ci
                pi = pr * ci + pi * cr
                pr = npr
            }
            freqs[k] = f
            power[k] = re * re + im * im
        }
        return Spectrum(freqs: freqs, power: power)
    }

    /// Heart rate (bpm) from the strongest spectral peak in 0.7–3.5 Hz, and SNR in dB
    /// (power within ±0.1 Hz of the peak and ±0.2 Hz of its 2nd harmonic vs. the rest up to 4 Hz).
    /// With `harmonic`, the peak search scores f by P(f) + P(2f) (heart sounds are rich in harmonics).
    /// `hrvTolerant` widens the signal windows in proportion to the rate (±(0.1 + 0.06·f0) Hz), because
    /// normal beat-to-beat variability smears the peak by ~6 % of f0; the standard ±0.1 Hz window
    /// (de Haan & Jeanne 2013) then reports a weak signal for perfectly good recordings.
    public static func heartRate(_ x: [Double], harmonic: Bool = false, hrvTolerant: Bool = false,
                                 fs: Double = DSP.fs) -> (bpm: Double, snr: Double) {
        guard x.count > 120 else { return (0, -99) }
        let sp = spectrum(x, fTop: harmonic ? 7.2 : 4.0, fs: fs)
        guard let k = sp.peak(lo: bandLo, hi: bandHi, harmonic: harmonic) else { return (0, -99) }
        return (60 * sp.freqs[k], sp.snr(at: k, hrvTolerant: hrvTolerant))
    }

    /// Heart rate robust to heart-rate variability and to harmonic-rich pulses.
    ///
    /// With normal HRV the spectral peak of a 20 s record is split into sub-peaks a few bpm apart and
    /// noise decides which one wins; at low heart rates (athletes, 45–55 bpm) a sharp pulse puts
    /// more power into its 2nd–4th harmonics than into the (band-pass attenuated) fundamental.
    /// So each candidate rate f is scored by the power in a comb of HRV-tolerant windows
    /// k·f ± (0.1 + 0.06·k·f) Hz up to the band edge (harmonics weighted ½, which keeps the
    /// sub-harmonic f/2 from collecting the same comb), provided the fundamental window holds at
    /// least 20 % of the strongest harmonic window (otherwise f is a sub-harmonic). The
    /// rate is the power-weighted centroid of the fundamental window. SNR (dB) is the comb's power
    /// against everything else from 0.6 to 4 Hz: all harmonics of the pulse count as signal.
    /// `harmonic` (chest envelopes) extends the comb to 7.2 Hz.
    public static func pulseRate(_ x: [Double], harmonic: Bool = false, fs: Double = DSP.fs) -> (bpm: Double, snr: Double) {
        guard x.count > 120 else { return (0, -99) }
        let top = harmonic ? 7.2 : 4.0
        let sp = spectrum(x, fTop: top, fs: fs)
        let p = sp.power
        var cum = [Double](repeating: 0, count: p.count + 1)
        for i in 0..<p.count { cum[i + 1] = cum[i] + p[i] }
        func index(_ f: Double) -> Int { Int(((f - Spectrum.f0Grid) / Spectrum.step).rounded()) }
        func band(_ lo: Double, _ hi: Double) -> Double {
            let a = max(0, index(lo)), b = min(p.count - 1, index(hi))
            return b >= a ? cum[b + 1] - cum[a] : 0
        }
        // comb windows of rate f (non-overlapping: a window never reaches into the next harmonic)
        func comb(_ f: Double, upTo fMax: Double) -> [Double] {
            var out: [Double] = []
            var k = 1.0
            while k * f <= fMax {
                let hw = min(0.1 + 0.06 * k * f, 0.45 * f)
                out.append(band(k * f - hw, k * f + hw))
                k += 1
            }
            return out
        }
        let combTop = harmonic ? top : bandHi
        var best = -1, bestP = -1.0
        for k in sp.freqs.indices where sp.freqs[k] >= bandLo && sp.freqs[k] <= bandHi {
            let c = comb(sp.freqs[k], upTo: combTop)
            guard let first = c.first, first >= 0.2 * (c.max() ?? 0) else { continue }
            let v = first + 0.5 * c.dropFirst().reduce(0, +)
            if v > bestP { bestP = v; best = k }
        }
        guard best >= 0 else { return (0, -99) }
        let f = sp.freqs[best], hw = min(0.1 + 0.06 * f, 0.45 * f)
        var num = 0.0, den = 0.0
        for k in max(0, index(f - hw))...min(p.count - 1, index(f + hw)) { num += sp.freqs[k] * p[k]; den += p[k] }
        let fc = den > 0 ? num / den : f
        let sig = comb(fc, upTo: top).reduce(0, +)
        let noise = band(Spectrum.f0Grid, top) - sig
        return (60 * fc, noise > 0 ? 10 * log10(max(sig, 1e-300) / noise) : 99)
    }

    /// Strongest peak within ±halfWidth bpm of `bpm`, with its power relative to the strongest in-band peak.
    /// Used to read the noisy face spectrum with the help of the clean contact signal.
    public static func guidedRate(_ x: [Double], near bpm: Double, halfWidth: Double,
                                  fs: Double = DSP.fs) -> (bpm: Double, snr: Double, relPower: Double)? {
        guard x.count > 120, bpm > 0 else { return nil }
        let sp = spectrum(x, fTop: 4.0, fs: fs)
        guard let g = sp.peak(lo: bandLo, hi: bandHi, harmonic: false),
              let k = sp.peak(lo: max(bandLo, (bpm - halfWidth) / 60), hi: min(bandHi, (bpm + halfWidth) / 60), harmonic: false),
              sp.power[g] > 0 else { return nil }
        return (60 * sp.freqs[k], sp.snr(at: k, hrvTolerant: false), sp.power[k] / sp.power[g])
    }

    // MARK: - Beats

    /// Systolic peaks (seconds), at least 0.6 of a beat period apart, with parabolic sub-sample refinement.
    public static func findPeaks(_ x: [Double], hrHz: Double, fs: Double = DSP.fs) -> [Double] {
        let n = x.count
        guard n > 3, hrHz > 0.3 else { return [] }
        let minDist = Int(0.6 * fs / hrHz)
        var cand: [Int] = []
        for i in 1..<(n - 1) where x[i] > 0 && x[i] >= x[i - 1] && x[i] > x[i + 1] { cand.append(i) }
        cand.sort { x[$0] > x[$1] }
        var taken: [Int] = []
        for c in cand where !taken.contains(where: { abs($0 - c) < minDist }) { taken.append(c) }
        taken.sort()
        return taken.map { i in
            let a = x[i - 1], b = x[i], c = x[i + 1]
            let den = a - 2 * b + c
            let off = abs(den) > 1e-12 ? min(0.5, max(-0.5, (a - c) * 0.5 / den)) : 0
            return (Double(i) + off) / fs
        }
    }

    /// Best Pearson correlation of b shifted by k samples against a (k in [minLag, maxLag] s).
    /// Positive lag = b happens later than a. `signed` false picks the largest |ρ| (and returns its sign).
    public static func xcorr(_ a: [Double], _ b: [Double], minLag: Double, maxLag: Double, signed: Bool,
                             fs: Double = DSP.fs) -> (corr: Double, lag: Double) {
        let n = min(a.count, b.count)
        let k0 = Int((minLag * fs).rounded(.down))
        let k1 = Int((maxLag * fs).rounded(.up))
        guard n > abs(k0) + abs(k1) + 10, k1 >= k0 else { return (0, 0) }
        var cs = [Double](repeating: 0, count: k1 - k0 + 1)
        var xs: [Double] = [], ys: [Double] = []
        xs.reserveCapacity(n); ys.reserveCapacity(n)
        for k in k0...k1 {
            xs.removeAll(keepingCapacity: true); ys.removeAll(keepingCapacity: true)
            for i in 0..<n {
                let j = i + k
                if j >= 0 && j < n { xs.append(a[i]); ys.append(b[j]) }
            }
            cs[k - k0] = pearson(xs, ys)
        }
        let score: (Double) -> Double = signed ? { $0 } : { abs($0) }
        var bi = 0
        for i in 1..<cs.count where score(cs[i]) > score(cs[bi]) { bi = i }
        var off = 0.0
        if bi > 0 && bi < cs.count - 1 {
            let y0 = score(cs[bi - 1]), y1 = score(cs[bi]), y2 = score(cs[bi + 1])
            let den = y0 - 2 * y1 + y2
            if abs(den) > 1e-12 { off = min(0.5, max(-0.5, (y0 - y2) * 0.5 / den)) }
        }
        return (cs[bi], (Double(k0 + bi) + off) / fs)
    }

    public struct BeatMatch: Sendable {
        /// Fraction of second-signal beats that found a face beat (one-to-one).
        public var ratio: Double
        /// Correlation of the inter-beat intervals of consecutive matched pairs (needs ≥ 5 pairs).
        public var ibiCorr: Double?
        /// Matched (face, second) beat times.
        public var pairs: [(face: Double, second: Double)]
        /// Aligned inter-beat intervals of consecutive matched pairs.
        public var faceIBI: [Double]
        public var secondIBI: [Double]
        /// Median of (second − face) over matched pairs.
        public var medianDelay: Double?
    }

    /// Pairs each second-signal beat with the nearest face beat (expected at second − lag), within `tol`.
    /// Kept for compatibility; the analyzer now uses `alignBeats` (monotone, symmetric coverage,
    /// IBIs only across consecutive beats on both sides).
    /// Fix vs. Android: matching is one-to-one, so one face beat cannot be counted for two finger beats.
    public static func matchBeats(face: [Double], second: [Double], lag: Double, tol: Double) -> BeatMatch {
        guard !face.isEmpty, !second.isEmpty else {
            return BeatMatch(ratio: 0, ibiCorr: nil, pairs: [], faceIBI: [], secondIBI: [], medianDelay: nil)
        }
        // nearest face beat for every second beat
        var nearest = [Int?](repeating: nil, count: second.count)
        var owner: [Int: (idx: Int, dist: Double)] = [:]
        for (i, s) in second.enumerated() {
            let target = s - lag
            var bestJ = 0
            var bestD = abs(face[0] - target)
            for j in 1..<face.count {
                let d = abs(face[j] - target)
                if d < bestD { bestD = d; bestJ = j }
            }
            guard bestD <= tol else { continue }
            if let o = owner[bestJ] {
                if bestD < o.dist { nearest[o.idx] = nil; owner[bestJ] = (i, bestD); nearest[i] = bestJ }
            } else {
                owner[bestJ] = (i, bestD); nearest[i] = bestJ
            }
        }
        var pairs: [(face: Double, second: Double)] = []
        for (i, j) in nearest.enumerated() { if let j { pairs.append((face[j], second[i])) } }
        var fI: [Double] = [], sI: [Double] = []
        for i in 0..<(second.count - 1) {
            if let c0 = nearest[i], let c1 = nearest[i + 1], face[c1] > face[c0] {
                sI.append(second[i + 1] - second[i])
                fI.append(face[c1] - face[c0])
            }
        }
        let delays = pairs.map { $0.second - $0.face }
        return BeatMatch(ratio: Double(pairs.count) / Double(second.count),
                         ibiCorr: sI.count >= 5 ? pearson(sI, fI) : nil,
                         pairs: pairs, faceIBI: fI, secondIBI: sI,
                         medianDelay: delays.isEmpty ? nil : median(delays))
    }

    /// A pulse-like reference wave from discrete beat times: the phase advances by 2π between
    /// consecutive beats (so beat-to-beat variability is kept) and the wave peaks on each beat.
    public static func beatWave(beats: [Double], start: Double, n: Int, fs: Double = DSP.fs) -> [Double] {
        var out = [Double](repeating: 0, count: max(0, n))
        guard beats.count >= 2, n > 0 else { return out }
        let b = beats.sorted()
        var j = 0
        for i in 0..<n {
            let t = start + Double(i) / fs
            while j + 1 < b.count - 1 && b[j + 1] <= t { j += 1 }
            let t0 = b[j], t1 = b[j + 1]
            let period = max(1e-3, t1 - t0)
            let phase = 2 * Double.pi * (t - t0) / period // extrapolates outside the beat range
            out[i] = cos(phase)
        }
        return out
    }

    /// Sample skewness (third standardised moment).
    public static func skewness(_ x: [Double]) -> Double {
        guard x.count > 2 else { return 0 }
        let m = mean(x), s = stdev(x)
        guard s > 0 else { return 0 }
        return x.reduce(0) { $0 + pow(($1 - m) / s, 3) } / Double(x.count)
    }
}
