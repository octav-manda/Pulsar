import Foundation

/// Beat timing at one fixed offset. Unmatched beats count against coverage; intervals spanning
/// a missing or extra beat are never used as IBI evidence.
public struct BeatAlignment: Sendable {
    public var coverage: Double = 0
    public var pairs: [(face: Double, second: Double)] = []
    /// Indices in the original, strictly increasing input sequences.
    public var indexPairs: [(face: Int, second: Int)] = []
    public var delays: [Double] = []
    public var medianDelay: Double? = nil
    /// 1.4826 × median absolute deviation of the per-beat delays (seconds).
    public var delayScatter: Double? = nil
    public var faceIBI: [Double] = []
    public var secondIBI: [Double] = []
    public var ibiCorr: Double? = nil
    /// Median absolute difference of consecutive, aligned IBIs (seconds).
    public var ibiMAE: Double? = nil

    public init() {}
}

extension DSP {
    /// Intersecting-tangent pulse feet, in seconds from the start of a positive blood-volume
    /// wave (systolic peak up). Detection uses only this wave and its own rate estimate.
    public static func pulseFeet(_ bv: [Double], hrHz: Double, fs: Double = DSP.fs) -> [Double] {
        guard bv.count >= 5, fs.isFinite, fs > 0, hrHz.isFinite, hrHz > 0.3,
              hrHz < fs / 2, bv.allSatisfy(\.isFinite) else { return [] }
        let period = fs / hrHz
        let lookback = max(1, Int(min(Double(bv.count - 1), (0.5 * period).rounded(.up))))
        var derivative = [Double](repeating: 0, count: bv.count)
        for i in 1..<(bv.count - 1) { derivative[i] = (bv[i + 1] - bv[i - 1]) * fs / 2 }

        var candidates: [(foot: Double, slope: Double, amplitude: Double)] = []
        for i in 2..<(bv.count - 2) where derivative[i] > 0
            && derivative[i] >= derivative[i - 1] && derivative[i] > derivative[i + 1] {
            let a = derivative[i - 1], b = derivative[i], c = derivative[i + 1]
            let den = a - 2 * b + c
            let off = den < 0 ? min(0.5, max(-0.5, 0.5 * (a - c) / den)) : 0
            let ts = (Double(i) + off) / fs
            let slope = b + 0.5 * (c - a) * off + 0.5 * den * off * off
            // Quadratic interpolation of the wave at the refined derivative maximum.
            let xs = bv[i] + 0.5 * (bv[i + 1] - bv[i - 1]) * off
                + 0.5 * (bv[i - 1] - 2 * bv[i] + bv[i + 1]) * off * off
            let lo = max(0, i - lookback)
            let trough = (lo..<i).min { bv[$0] < bv[$1] }!
            let amplitude = xs - bv[trough]
            guard amplitude > 0, slope > 0 else { continue }
            let foot = min(ts, max(Double(trough) / fs, ts - amplitude / slope))
            candidates.append((foot, slope, amplitude))
        }
        // Strongest upstrokes win conflicts, including dicrotic upstrokes. Apply the amplitude
        // gate against those beat candidates, so small derivative ripples cannot set the median.
        candidates.sort { $0.slope == $1.slope ? $0.foot < $1.foot : $0.slope > $1.slope }
        var beats: [(foot: Double, slope: Double, amplitude: Double)] = []
        for c in candidates where !beats.contains(where: { abs($0.foot - c.foot) < 0.6 / hrHz }) {
            beats.append(c)
        }
        let minimum = 0.3 * median(beats.map(\.amplitude))
        return beats.filter { $0.amplitude >= minimum }.map(\.foot).sorted()
    }

    /// Monotone one-to-one matching at `second - lag`, within `tol` seconds. Maximises the
    /// number of matches, then minimises squared timing error. Skips explicitly represent
    /// missing/extra beats; neither the offset nor either sequence is warped or refitted.
    /// Non-finite or non-increasing beat sequences, or invalid lag/tolerance, return no matches.
    public static func alignBeats(face: [Double], second: [Double], lag: Double, tol: Double) -> BeatAlignment {
        var result = BeatAlignment()
        guard !face.isEmpty, !second.isEmpty, lag.isFinite, tol.isFinite, tol >= 0,
              face.allSatisfy(\.isFinite), second.allSatisfy(\.isFinite),
              zip(face, face.dropFirst()).allSatisfy({ $0 < $1 }),
              zip(second, second.dropFirst()).allSatisfy({ $0 < $1 }) else { return result }
        let n = face.count, m = second.count, width = m + 1
        var counts = [Int](repeating: 0, count: (n + 1) * width)
        var costs = [Double](repeating: 0, count: counts.count)
        var steps = [UInt8](repeating: 0, count: counts.count)
        for i in (0..<n).reversed() {
            for j in (0..<m).reversed() {
                let k = i * width + j, down = k + width, right = k + 1
                var best = down
                steps[k] = 1 // missing second beat
                if counts[right] > counts[best] || (counts[right] == counts[best] && costs[right] < costs[best]) {
                    best = right; steps[k] = 2 // extra second beat
                }
                counts[k] = counts[best]; costs[k] = costs[best]
                let error = second[j] - face[i] - lag, diagonal = down + 1
                if abs(error) <= tol {
                    let count = counts[diagonal] + 1, cost = costs[diagonal] + error * error
                    if count > counts[k] || (count == counts[k] && cost <= costs[k]) {
                        counts[k] = count; costs[k] = cost; steps[k] = 3
                    }
                }
            }
        }
        var i = 0, j = 0
        while i < n && j < m {
            switch steps[i * width + j] {
            case 1: i += 1
            case 2: j += 1
            default:
                result.indexPairs.append((i, j))
                result.pairs.append((face[i], second[j]))
                i += 1; j += 1
            }
        }
        result.coverage = 2 * Double(result.pairs.count) / Double(n + m)
        result.delays = result.pairs.map { $0.second - $0.face }
        if !result.delays.isEmpty {
            let center = median(result.delays)
            result.medianDelay = center
            result.delayScatter = 1.4826 * median(result.delays.map { abs($0 - center) })
        }
        for (a, b) in zip(result.indexPairs, result.indexPairs.dropFirst())
            where b.face == a.face + 1 && b.second == a.second + 1 {
            result.faceIBI.append(face[b.face] - face[a.face])
            result.secondIBI.append(second[b.second] - second[a.second])
        }
        if result.faceIBI.count >= 5 { result.ibiCorr = pearson(result.faceIBI, result.secondIBI) }
        if !result.faceIBI.isEmpty {
            result.ibiMAE = median(zip(result.faceIBI, result.secondIBI).map { abs($0 - $1) })
        }
        return result
    }
}
