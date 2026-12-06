import Foundation

// Face pulse extraction: PBV projection, multi-region fusion and motion-burst gating.
// Everything here uses the face video only. Nothing is guided by the contact signal, so an
// impostor's face cannot be made to look like the finger/chest/wearable reference.

extension DSP {
    /// Blood-volume-pulse signature: relative pulsatile amplitude of R, G, B in skin under white
    /// light (de Haan & van Leest 2014). Real cameras deviate by a few percent; the diagonal
    /// loading in `pbv` keeps the projection robust to that mismatch.
    public static let pbvSignature = (r: 0.33, g: 0.77, b: 0.53)

    /// x[i] / (centred moving mean over `win` samples) − 1: relative colour change, free of the DC level.
    static func relativeChange(_ x: [Double], win: Int) -> [Double] {
        let n = x.count
        guard n > 0 else { return [] }
        var cum = [Double](repeating: 0, count: n + 1)
        for i in 0..<n { cum[i + 1] = cum[i] + x[i] }
        var out = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let a = max(0, i - win / 2), b = min(n, i + win / 2 + 1)
            let m = (cum[b] - cum[a]) / Double(b - a)
            out[i] = abs(m) > 1e-9 ? x[i] / m - 1 : 0
        }
        return out
    }

    /// PBV rPPG (de Haan & van Leest 2014): per window, the projection w = Q⁻¹·Pbv / (Pbvᵀ·Q⁻¹·Pbv)
    /// of the band-passed relative colour changes, where Q is their 3×3 covariance. It passes the
    /// pulse direction with unit gain and minimises everything else, so sensor noise is weighted by
    /// its inverse variance per channel and artefacts along any other colour direction (shading,
    /// specular glints, coloured ambient light) are cancelled. POS only has one degree of freedom
    /// for that and fails as soon as two artefact directions are present.
    ///
    /// Q gets a diagonal loading of `loading` × the median window power (not the window's own
    /// power): in clean windows that pulls the projection towards the plain signature (robust to a
    /// camera whose signature deviates), while in windows with large artefacts the loading is small
    /// relative to Q and the full artefact cancellation is kept. Windows of `window` s are
    /// overlap-added with a periodic Hann window (hop = half a window).
    /// Output polarity matches `pos`: inverted blood volume.
    public static func pbv(r: [Double], g: [Double], b: [Double], fs: Double = DSP.fs,
                           window: Double = 2.0, loading: Double = 0.3) -> [Double] {
        let n = r.count
        let l = Int((window * fs).rounded())
        guard n > l, l >= 8, g.count == n, b.count == n else { return [Double](repeating: 0, count: n) }
        let nw = Int((1.6 * fs).rounded())
        let c = [bandpass(relativeChange(r, win: nw), fs: fs),
                 bandpass(relativeChange(g, win: nw), fs: fs),
                 bandpass(relativeChange(b, win: nw), fs: fs)]
        let hop = l / 2
        var starts: [Int] = []
        var st = 0
        while st + l <= n { starts.append(st); st += hop }
        if let last = starts.last, last + l < n { starts.append(n - l) } // cover the tail
        var qs: [[Double]] = [] // 3×3 row-major
        for st in starts {
            var q = [Double](repeating: 0, count: 9)
            for i in 0..<3 {
                for j in i..<3 {
                    var s = 0.0
                    for k in st..<(st + l) { s += c[i][k] * c[j][k] }
                    q[3 * i + j] = s / Double(l); q[3 * j + i] = q[3 * i + j]
                }
            }
            qs.append(q)
        }
        let load = loading * median(qs.map { ($0[0] + $0[4] + $0[8]) / 3 })
        let p = [pbvSignature.r, pbvSignature.g, pbvSignature.b]
        var h = [Double](repeating: 0, count: n)
        var wsum = [Double](repeating: 0, count: n)
        for (q0, st) in zip(qs, starts) {
            var q = q0
            q[0] += load; q[4] += load; q[8] += load
            guard let inv = invert3(q) else { continue }
            var w = [0.0, 0.0, 0.0]
            for i in 0..<3 { for j in 0..<3 { w[i] += inv[3 * i + j] * p[j] } }
            let den = w[0] * p[0] + w[1] * p[1] + w[2] * p[2]
            guard abs(den) > 1e-12 else { continue }
            for k in 0..<l {
                let hw = 0.5 - 0.5 * cos(2 * Double.pi * Double(k) / Double(l))
                let i = st + k
                h[i] += hw * (w[0] * c[0][i] + w[1] * c[1][i] + w[2] * c[2][i]) / den
                wsum[i] += hw
            }
        }
        // the Hann windows sum to 1 inside; only the first/last half window needs normalising
        for i in 0..<n { h[i] /= max(wsum[i], 0.25) }
        return h
    }

    /// Inverse of a symmetric 3×3 matrix (row-major), nil if singular.
    static func invert3(_ m: [Double]) -> [Double]? {
        let a = m[0], b = m[1], c = m[2], d = m[3], e = m[4], f = m[5], g = m[6], h = m[7], i = m[8]
        let A = e * i - f * h, B = -(d * i - f * g), C = d * h - e * g
        let det = a * A + b * B + c * C
        guard abs(det) > 1e-300 else { return nil }
        return [A / det, -(b * i - c * h) / det, (b * f - c * e) / det,
                B / det, (a * i - c * g) / det, -(a * f - c * d) / det,
                C / det, -(a * h - b * g) / det, (a * e - b * d) / det]
    }

    /// Local variance of x over a centred window of `win` samples.
    static func localVariance(_ x: [Double], win: Int) -> [Double] {
        let n = x.count
        guard n > 0 else { return [] }
        var c1 = [Double](repeating: 0, count: n + 1), c2 = c1
        for i in 0..<n { c1[i + 1] = c1[i] + x[i]; c2[i + 1] = c2[i] + x[i] * x[i] }
        return (0..<n).map { i in
            let a = max(0, i - win / 2), b = min(n, i + win / 2 + 1)
            let k = Double(b - a), m = (c1[b] - c1[a]) / k
            return max(0, (c2[b] - c2[a]) / k - m * m)
        }
    }

    /// Robust amplitude gate against motion bursts: where the local RMS (1 s) exceeds `k` times
    /// its median over the record, the signal is scaled down to that level. A head turn is often
    /// 10× the pulse; left alone it dominates every correlation it touches. Returns the gated
    /// signal and the fraction of samples that were attenuated.
    public static func amplitudeGate(_ x: [Double], k: Double = 2.5, fs: Double = DSP.fs) -> (x: [Double], gated: Double) {
        let n = x.count
        guard n > Int(3 * fs) else { return (x, 0) }
        let rms = localVariance(x, win: Int(fs)).map { $0.squareRoot() }
        let ref = median(rms)
        guard ref > 1e-12 else { return (x, 0) }
        var out = x
        var cnt = 0
        for i in 0..<n where rms[i] > k * ref {
            out[i] = x[i] * k * ref / rms[i]
            cnt += 1
        }
        return (out, Double(cnt) / Double(n))
    }
}

/// Face pulse extraction shared by `analyze` and `liveWaves`.
enum FacePulse {
    /// Uniform-grid colour channels of one face series (whole face or one region).
    struct Channels {
        var r: [Double], g: [Double], b: [Double]
        /// Grid samples without data (region not visible); empty = all valid.
        var invalid: [Bool]
        var validFraction: Double
    }

    struct Result {
        /// Band-passed pulse (inverted blood volume, like POS), not normalised.
        var wave: [Double]
        var regionsUsed: Int
        var regionWeights: [Double]
        var gatedFraction: Double
        var description: String
    }

    /// Resamples the visible samples of region `idx` and marks grid points that are further than
    /// 0.1 s from any visible sample as invalid.
    static func regionChannels(_ frames: [FaceRegions], idx: Int, start: Double, n: Int, fs: Double = DSP.fs) -> Channels? {
        var pts: [RGBSample] = []
        pts.reserveCapacity(frames.count)
        for f in frames where idx < f.regions.count {
            if let s = f.regions[idx], s.r.isFinite, s.g.isFinite, s.b.isFinite { pts.append(RGBSample(t: f.t, r: s.r, g: s.g, b: s.b)) }
        }
        guard pts.count > 30 else { return nil }
        pts.sort { $0.t < $1.t }
        var invalid = [Bool](repeating: false, count: n)
        var j = 0
        for i in 0..<n {
            let t = start + Double(i) / fs
            while j + 1 < pts.count && pts[j + 1].t <= t { j += 1 }
            var d = abs(pts[j].t - t)
            if j + 1 < pts.count { d = min(d, abs(pts[j + 1].t - t)) }
            invalid[i] = d > 0.1
        }
        let valid = Double(invalid.filter { !$0 }.count) / Double(max(1, n))
        return Channels(r: DSP.resample(pts.map { ($0.t, $0.r) }, start: start, n: n),
                        g: DSP.resample(pts.map { ($0.t, $0.g) }, start: start, n: n),
                        b: DSP.resample(pts.map { ($0.t, $0.b) }, start: start, n: n),
                        invalid: invalid, validFraction: valid)
    }

    /// Masks challenge artefacts (flashes) on the colour channels and refills them periodically.
    static func mask(_ c: inout Channels, gaps: [(a: Double, b: Double)], n: Int, period: Int?) {
        var ranges: [ClosedRange<Int>] = []
        for g in gaps {
            DSP.maskInterval(&c.r, from: g.a, to: g.b)
            DSP.maskInterval(&c.g, from: g.a, to: g.b)
            DSP.maskInterval(&c.b, from: g.a, to: g.b)
            if let rg = DSP.gapRange(from: g.a, to: g.b, n: n) { ranges.append(rg) }
        }
        if let p = period, !ranges.isEmpty {
            DSP.fillGapsPeriodic(&c.r, gaps: ranges, period: p)
            DSP.fillGapsPeriodic(&c.g, gaps: ranges, period: p)
            DSP.fillGapsPeriodic(&c.b, gaps: ranges, period: p)
        }
    }

    static func project(_ c: Channels) -> [Double] {
        DSP.bandpass(DSP.pbv(r: c.r, g: c.g, b: c.b))
    }

    /// Fuses per-region pulses by maximal-ratio combining: h_i = a_i·s + n_i is weighted by
    /// a_i / σ_i²(t). σ_i²(t) is the local (1 s) variance, so a region hit by a motion burst or a
    /// glint drops out exactly while it lasts; a_i (pulse amplitude) is estimated globally from the
    /// share of the region's spectrum at the face's own heart rate. Regions that are not visible
    /// get weight 0. Returns nil if fewer than one region is usable.
    static func fuse(_ waves: [[Double]], invalid: [[Bool]], fs: Double = DSP.fs) -> (wave: [Double], weights: [Double])? {
        guard let n = waves.first?.count, n > 120 else { return nil }
        // the face's own rate: from the equal-weight sum of the regions (no contact signal involved)
        var sum = [Double](repeating: 0, count: n)
        for (w, inv) in zip(waves, invalid) {
            let z = DSP.zscore(w)
            for i in 0..<n where inv.isEmpty || !inv[i] { sum[i] += z[i] }
        }
        let f0 = DSP.heartRate(sum).bpm / 60
        var amps: [Double] = [], vars: [[Double]] = []
        for (w, inv) in zip(waves, invalid) {
            let v = DSP.localVariance(w, win: Int(fs))
            let validVar = v.indices.filter { inv.isEmpty || !inv[$0] }.map { v[$0] }
            var share = 0.0
            if f0 > 0 {
                let sp = DSP.spectrum(w, fTop: 4.0, fs: fs)
                var sig = 0.0, tot = 0.0
                for (k, f) in sp.freqs.enumerated() where f >= DSP.bandLo && f <= DSP.bandHi {
                    tot += sp.power[k]
                    if abs(f - f0) <= 0.15 || abs(f - 2 * f0) <= 0.3 { sig += sp.power[k] }
                }
                share = tot > 0 ? sig / tot : 0
            }
            amps.append((share * DSP.median(validVar)).squareRoot())
            vars.append(v)
        }
        guard amps.contains(where: { $0 > 0 }) else { return nil }
        var out = [Double](repeating: 0, count: n)
        var wTot = [Double](repeating: 0, count: waves.count)
        for i in 0..<n {
            var num = 0.0, den = 0.0
            for r in waves.indices {
                if !invalid[r].isEmpty && invalid[r][i] { continue }
                let w = amps[r] / max(vars[r][i], 1e-18)
                num += w * waves[r][i]; den += w
                wTot[r] += w
            }
            out[i] = den > 0 ? num / den : 0
        }
        let tot = wTot.reduce(0, +)
        return (out, tot > 0 ? wTot.map { $0 / tot } : wTot)
    }

    /// The face pulse from the whole-face mean (`plain`, already masked) or, when region data is
    /// given and usable, from the fused regions. Ends with the motion-burst gate.
    static func extract(plain: Channels, regions: [FaceRegions]?, start: Double, n: Int,
                        gaps: [(a: Double, b: Double)], period: Int?) -> Result {
        if let frames = regions, !frames.isEmpty {
            let count = frames.map(\.regions.count).max() ?? 0
            var waves: [[Double]] = [], invalid: [[Bool]] = []
            for idx in 0..<count {
                guard var c = regionChannels(frames, idx: idx, start: start, n: n), c.validFraction >= 0.5 else { continue }
                mask(&c, gaps: gaps, n: n, period: period)
                waves.append(project(c)); invalid.append(c.invalid)
            }
            if !waves.isEmpty, let f = fuse(waves, invalid: invalid) {
                // instants where no region was visible: continue the pulse periodically
                var holes: [ClosedRange<Int>] = []
                var i = 0
                while i < n {
                    if invalid.allSatisfy({ $0[i] }) {
                        var j = i
                        while j + 1 < n && invalid.allSatisfy({ $0[j + 1] }) { j += 1 }
                        holes.append(i...j); i = j + 1
                    } else { i += 1 }
                }
                var wave = f.wave
                if let p = period, !holes.isEmpty { DSP.fillGapsPeriodic(&wave, gaps: holes, period: p) }
                let g = DSP.amplitudeGate(wave)
                let ws = f.weights.map { String(format: "%.0f", $0 * 100) }.joined(separator: "/")
                return Result(wave: g.x, regionsUsed: waves.count, regionWeights: f.weights, gatedFraction: g.gated,
                              description: "PBV, \(waves.count) regions (weights \(ws) %)"
                                + (g.gated > 0 ? String(format: ", %.0f%% motion-gated", g.gated * 100) : ""))
            }
        }
        let g = DSP.amplitudeGate(project(plain))
        return Result(wave: g.x, regionsUsed: 0, regionWeights: [], gatedFraction: g.gated,
                      description: "PBV, whole face" + (g.gated > 0 ? String(format: ", %.0f%% motion-gated", g.gated * 100) : ""))
    }
}
