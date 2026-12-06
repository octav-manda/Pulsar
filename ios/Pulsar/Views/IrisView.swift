import PulseCore
import SwiftUI

/// An iris generated from the person's own heartbeat.
/// Its fibres are shaped by the beat-to-beat intervals (no two people get the same one) and the
/// pupil beats with the measured rhythm, replaying the real interval sequence. Without a matching
/// heart it stays grey and still.
struct IrisView: View {
    let report: AnalysisReport?

    private var idle: Bool { report == nil }
    private var alive: Bool { report?.isHuman ?? true }
    private var hr: Double {
        guard let report else { return 64 }
        return max(40, report.secondHR > 0 ? report.secondHR : report.faceHR)
    }

    /// Beat intervals to replay: the measured ones, or a steady rhythm if too few were matched.
    private var intervals: [Double] {
        let ibis = (report?.secondIBI ?? []).filter { $0 > 0.3 && $0 < 1.6 }
        return ibis.count >= 4 ? ibis : [60 / hr]
    }

    var body: some View {
        TimelineView(.animation(paused: !alive)) { tl in
            Canvas { ctx, size in
                draw(ctx, size, t: tl.date.timeIntervalSinceReferenceDate)
            }
        }
        .accessibilityLabel(idle ? "A gently breathing blue iris" : (alive ? "Your iris, beating with your heartbeat" : "A still grey iris"))
    }

    private func pulse(at t: Double) -> Double {
        let iv = intervals
        let total = iv.reduce(0, +)
        var phase = t.truncatingRemainder(dividingBy: total)
        for x in iv {
            if phase < x { return exp(-phase / 0.16) }
            phase -= x
        }
        return 0
    }

    private func draw(_ ctx: GraphicsContext, _ size: CGSize, t: Double) {
        let c = CGPoint(x: size.width / 2, y: size.height / 2)
        let R = min(size.width, size.height) / 2 * 0.95
        let beat = idle ? (0.5 + 0.5 * sin(t * 2 * .pi / 5)) : (alive ? pulse(at: t) : 0)
        // HR → hue: calm cyan at 50 bpm to warm pink at 120 bpm
        let hue = idle ? 0.58 : (alive ? 0.52 + min(1, max(0, (hr - 50) / 70)) * 0.42 : 0)
        let sat = alive ? 0.75 : 0.0
        var rng = SplitMix64(seed: seed)

        // A soft luminous rim stays inside the canvas, with no rectangular clipping.
        if alive {
            let glow = Path(ellipseIn: CGRect(x: c.x - R * 1.05, y: c.y - R * 1.05, width: R * 2.1, height: R * 2.1))
            ctx.fill(glow, with: .radialGradient(
                Gradient(colors: [.clear, Color(hue: hue, saturation: 0.7, brightness: 0.8).opacity(0.18 + beat * 0.08), .clear]),
                center: c, startRadius: R * 0.88, endRadius: R * 1.05))
        }

        // Iris body
        let disk = Path(ellipseIn: CGRect(x: c.x - R, y: c.y - R, width: 2 * R, height: 2 * R))
        ctx.fill(disk, with: .radialGradient(
            Gradient(colors: [Color(hue: hue, saturation: sat, brightness: 0.55),
                              Color(hue: (hue + 0.08).truncatingRemainder(dividingBy: 1), saturation: sat, brightness: 0.35),
                              Color(hue: hue, saturation: sat * 0.8, brightness: 0.12)]),
            center: c, startRadius: R * 0.2, endRadius: R))

        // fibres: one per slot, wiggle driven by the interval sequence (heart-rate variability)
        let ibis = irisIntervals
        let meanIBI = ibis.isEmpty ? 60 / hr : DSP.mean(ibis)
        let pupilR = R * (0.27 + 0.05 * beat)
        let fibres = 170
        for i in 0..<fibres {
            let a = 2 * Double.pi * Double(i) / Double(fibres) + Double.random(in: -0.02...0.02, using: &rng)
            let dev = ibis.isEmpty ? 0 : (ibis[i % ibis.count] - meanIBI) / max(0.02, meanIBI) // ± a few %
            let wig = (dev * 6 + Double.random(in: -0.15...0.15, using: &rng)) * (alive ? 1 : 0.2)
            let r0 = pupilR * 1.05, r1 = R * Double.random(in: 0.82...0.98, using: &rng)
            let mid = (r0 + r1) / 2
            let a2 = a + wig * 0.12
            var p = Path()
            p.move(to: CGPoint(x: c.x + r0 * cos(a), y: c.y + r0 * sin(a)))
            p.addQuadCurve(to: CGPoint(x: c.x + r1 * cos(a + wig * 0.05), y: c.y + r1 * sin(a + wig * 0.05)),
                           control: CGPoint(x: c.x + mid * cos(a2), y: c.y + mid * sin(a2)))
            let bright = Double.random(in: 0.55...1, using: &rng)
            ctx.stroke(p, with: .color(Color(hue: (hue + Double.random(in: -0.04...0.04, using: &rng) + 1).truncatingRemainder(dividingBy: 1),
                                             saturation: sat * 0.7, brightness: bright).opacity(0.55)),
                       lineWidth: CGFloat(Double.random(in: 0.6...1.8, using: &rng)))
        }

        // collarette: a wavy ring whose shape is the interval sequence itself
        var col = Path()
        let steps = 240
        for k in 0...steps {
            let a = 2 * Double.pi * Double(k) / Double(steps)
            var rr = R * 0.5
            for (j, x) in ibis.prefix(8).enumerated() {
                rr += R * 0.025 * ((x - meanIBI) / max(0.02, meanIBI)) * 8 * sin(Double(j + 3) * a + Double(j))
            }
            rr *= 1 + 0.03 * beat
            let pt = CGPoint(x: c.x + rr * cos(a), y: c.y + rr * sin(a))
            k == 0 ? col.move(to: pt) : col.addLine(to: pt)
        }
        ctx.stroke(col, with: .color(Color(hue: hue, saturation: sat * 0.5, brightness: 0.9).opacity(0.45)), lineWidth: 1.5)

        // limbal ring
        ctx.stroke(disk, with: .color(.black.opacity(0.75)), lineWidth: R * 0.06)

        // pupil + catchlight
        let pupil = Path(ellipseIn: CGRect(x: c.x - pupilR, y: c.y - pupilR, width: 2 * pupilR, height: 2 * pupilR))
        ctx.fill(pupil, with: .color(.black))
        let hl = R * 0.09
        ctx.fill(Path(ellipseIn: CGRect(x: c.x + pupilR * 0.25, y: c.y - pupilR * 0.75, width: hl, height: hl * 0.8)),
                 with: .color(.white.opacity(0.8)))

    }

    private var irisIntervals: [Double] {
        guard let report else {
            return (0..<24).map { index -> Double in
                let phase = Double(index)
                let slow = 0.035 * sin(phase * 0.83)
                let detail = 0.012 * cos(phase * 1.7)
                return 0.94 + slow + detail
            }
        }
        return report.secondIBI.isEmpty ? report.faceIBI : report.secondIBI
    }

    private var seed: UInt64 {
        var h: UInt64 = 1469598103934665603
        for x in (report?.secondIBI ?? []) + (report?.faceIBI ?? []) {
            h = (h ^ UInt64(max(0, Int(x * 1000)))) &* 1099511628211
        }
        return h
    }
}
