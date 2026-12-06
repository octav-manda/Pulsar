import Foundation

/// One TrueDepth measurement of the face's 3-D shape during the scan.
public struct ReliefSample: Sendable, Equatable {
    public var t: Double
    /// Depth relief of the face in metres: p95 − p5 of the depth residuals after removing the face's
    /// best-fit plane (see `FaceRelief.measure`).
    public var relief: Double
    /// Fraction of the sampled face pixels that had a valid depth.
    public var valid: Double
    public init(t: Double, relief: Double, valid: Double) {
        self.t = t; self.relief = relief; self.valid = valid
    }
}

/// Liveness from shape: a face has centimetres of relief (nose, eye sockets, cheeks curving away);
/// a screen or a photo is flat. Measured against the best-fit plane, so a tilted screen is still flat.
public enum FaceRelief {
    /// `x`, `y` in any planar unit (depth-map pixels), `z` depth in metres. Background pixels at the
    /// edge of the face box (more than 8 cm behind the median) are dropped; the plane is fitted by least
    /// squares, then refitted without the 15 % of points farthest from it (so the nose does not tilt
    /// it). Returns p95 − p5 of the residuals of all kept points, or nil with fewer than 60 points.
    public static func measure(x: [Double], y: [Double], z: [Double]) -> Double? {
        let n = min(x.count, y.count, z.count)
        guard n >= 60 else { return nil }
        let med = DSP.median(Array(z.prefix(n)))
        var px: [Double] = [], py: [Double] = [], pz: [Double] = []
        px.reserveCapacity(n); py.reserveCapacity(n); pz.reserveCapacity(n)
        for i in 0..<n where z[i].isFinite && z[i] > 0 && z[i] < med + 0.08 {
            px.append(x[i]); py.append(y[i]); pz.append(z[i])
        }
        guard pz.count >= 60, var plane = fitPlane(px, py, pz, use: nil) else { return nil }
        var res = residuals(px, py, pz, plane)
        let cut = percentile(res.map(abs), 0.85)
        let keep = res.map { abs($0) <= cut }
        if let p = fitPlane(px, py, pz, use: keep) { plane = p; res = residuals(px, py, pz, plane) }
        return percentile(res, 0.95) - percentile(res, 0.05)
    }

    private static func residuals(_ x: [Double], _ y: [Double], _ z: [Double], _ p: (Double, Double, Double)) -> [Double] {
        (0..<z.count).map { z[$0] - (p.0 * x[$0] + p.1 * y[$0] + p.2) }
    }

    /// Least-squares z = a·x + b·y + c (centred for conditioning), over the points with `use[i]`.
    private static func fitPlane(_ x: [Double], _ y: [Double], _ z: [Double], use: [Bool]?) -> (Double, Double, Double)? {
        var cnt = 0.0, mx = 0.0, my = 0.0, mz = 0.0
        for i in 0..<z.count where use?[i] ?? true { cnt += 1; mx += x[i]; my += y[i]; mz += z[i] }
        guard cnt >= 3 else { return nil }
        mx /= cnt; my /= cnt; mz /= cnt
        var sxx = 0.0, sxy = 0.0, syy = 0.0, sxz = 0.0, syz = 0.0
        for i in 0..<z.count where use?[i] ?? true {
            let dx = x[i] - mx, dy = y[i] - my, dz = z[i] - mz
            sxx += dx * dx; sxy += dx * dy; syy += dy * dy; sxz += dx * dz; syz += dy * dz
        }
        let det = sxx * syy - sxy * sxy
        guard abs(det) > 1e-12 else { return nil }
        let a = (sxz * syy - syz * sxy) / det
        let b = (syz * sxx - sxz * sxy) / det
        return (a, b, mz - a * mx - b * my)
    }

    private static func percentile(_ v: [Double], _ p: Double) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        let pos = p * Double(s.count - 1)
        let i = Int(pos), f = pos - Double(i)
        return i + 1 < s.count ? s[i] * (1 - f) + s[i + 1] * f : s[i]
    }
}
