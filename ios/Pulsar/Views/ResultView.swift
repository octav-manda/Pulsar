import Charts
import PulseCore
import SwiftUI

enum ResultCopy {
    static func secondWord(_ mode: SecondMode) -> String {
        switch mode {
        case .finger: return "finger"
        case .chest: return "chest"
        case .wearable: return "sensor"
        }
    }

    static func make(report: AnalysisReport) -> (headline: String, tip: String) {
        let word = secondWord(report.mode)
        if report.isHuman {
            return ("You're a live human.", "Your face and \(word) share the same heartbeat.")
        }
        guard let check = report.checks.first(where: { !$0.passed && $0.blocking }) else {
            return ("We couldn't verify you this time.", "Hold still and try again.")
        }
        switch check.key {
        case .faceSeen, .enoughData:
            return ("We lost sight of your face.", "Keep your face in the frame, in even light.")
        case .secondPresent:
            switch report.mode {
            case .finger: return ("Your finger moved off the camera.", "Keep your fingertip on the lens the whole time.")
            case .chest: return ("We couldn't hear your heartbeat.", "Press the phone's bottom edge to your chest and stay quiet.")
            case .wearable: return ("Your sensor stopped sending beats.", "Make sure the strap is snug and touching skin.")
            }
        case .facePulse:
            return ("We couldn't read a pulse from your face.", "Try brighter, even light and hold still.")
        case .secondPulse:
            switch report.mode {
            case .finger: return ("Your fingertip pulse was too weak.", "Cover the lens fully and press lightly.")
            case .chest: return ("Your heartbeat was too faint.", "Move the phone slightly left and press firmly.")
            case .wearable: return ("Your sensor's signal was too weak.", "Wet the strap's electrodes and tighten it.")
            }
        case .sameRate, .sameHeart, .inSync, .beatMatch, .beatDelay:
            return ("Your face and \(word) heartbeats didn't match.", "If that was you, hold still and try again.")
        case .challenge:
            switch report.mode {
            case .finger: return ("The camera didn't see the flash blink.", "Keep your fingertip on the lens the whole time.")
            case .chest: return ("The sound check didn't come through.", "Turn the volume up and stay quiet.")
            case .wearable: return flashCopy
            }
        case .colorFlash:
            return flashCopy
        case .face3D:
            return ("We couldn't confirm a real face.", "Face the front camera directly, with nothing in front of it.")
        }
    }

    private static var flashCopy: (headline: String, tip: String) {
        ("Your face didn't react to the screen flashes.", "Face the screen directly, about 30 cm away.")
    }
}

/// The signed answer for the website, shown big and bright for the computer's camera.
struct ProofCard: View {
    @EnvironmentObject var model: AppModel
    let proof: String
    let site: String

    var body: some View {
        VStack(spacing: 14) {
            VStack(spacing: 4) {
                Text("Show this to \(site)").font(.system(size: 20, weight: .semibold))
                Text("Hold it up to the computer's camera, about 20 cm away.")
                    .font(.system(size: 14)).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
            }
            if let img = QRImage.make(proof) {
                Image(uiImage: img).interpolation(.none).resizable().scaledToFit()
                    .padding(14).background(.white, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .frame(maxWidth: 330)
                    .accessibilityLabel("Signed proof code for \(site)")
            }
            Label("Signed on this iPhone · key \(DeviceKey.shared.fingerprint)", systemImage: "lock.shield.fill")
                .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.muted)
        }
        .padding(18).frame(maxWidth: .infinity)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onAppear { model.setBright(true) }
        .onDisappear { model.setBright(false) }
    }
}

struct ResultView: View {
    @EnvironmentObject var model: AppModel
    /// Hidden "under the hood" sheet for demos: long-press the result circle.
    @State private var showDetails = ProcessInfo.processInfo.arguments.contains("-demoDetails")

    var body: some View {
        if let report = model.report { content(report) }
    }

    private func content(_ report: AnalysisReport) -> some View {
        let copy = ResultCopy.make(report: report)
        let word = ResultCopy.secondWord(report.mode)
        let heartRate = report.secondHR > 0 ? report.secondHR : report.faceHR
        return ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                ReportHeader(title: "Verification Report",
                             subtitle: "Today at \(model.reportDate.formatted(date: .omitted, time: .shortened))",
                             leading: HeaderButton(systemName: "xmark") { model.backToStart() })
                VStack(alignment: .leading, spacing: 10) {
                    Headline(copy.headline)
                    Text(copy.tip).font(.system(size: 16, weight: .regular)).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let proof = model.proof, let site = model.webChallenge?.site {
                    ProofCard(proof: proof, site: site)
                } else if !report.isHuman, let site = model.webChallenge?.site {
                    Label("\(site) is still waiting. Scan again to retry.", systemImage: "desktopcomputer")
                        .font(.system(size: 14)).foregroundStyle(Theme.muted)
                }
                IrisView(report: report)
                    .frame(width: 240, height: 240)
                    .contentShape(Circle())
                    .onLongPressGesture(minimumDuration: 0.8) { showDetails = true }
                    .overlay(alignment: .bottom) {
                        Pill(text: report.isHuman ? "Verified" : "Not verified", color: report.isHuman ? Theme.good : Theme.bad)
                            .background(Theme.bg.opacity(0.95), in: Capsule())
                            .offset(y: 12)
                    }
                    .frame(maxWidth: .infinity).padding(.bottom, 12)
                // Beat delay only means something when both signals are the same heart.
                MetricGrid(metrics: report.isHuman ? [
                    Metric(label: "Heart rate", value: heartRate > 0 ? "\(Int(heartRate))" : "—", unit: "bpm"),
                    Metric(label: "Beat delay", value: report.beatPTT.map { ms in
                        let v = Int((ms * 1000).rounded())
                        return v < 0 ? "\u{2212}\(-v)" : "\(v)"
                    } ?? "—", unit: "ms"),
                    Metric(label: "Match", value: "\(Int(report.confidence))", unit: "%")
                ] : [
                    Metric(label: "Heart rate", value: heartRate > 0 ? "\(Int(heartRate))" : "—", unit: "bpm"),
                    Metric(label: "Match", value: "\(Int(report.confidence))", unit: "%")
                ], columns: report.isHuman ? 3 : 2)

                if report.isHuman && report.faceIBI.count >= 3 {
                    Card {
                        Text("Heartbeat rhythm").font(.system(size: 20, weight: .semibold))
                        Text("Your face and \(word) beat by beat.")
                            .font(.system(size: 14, weight: .regular)).foregroundStyle(Theme.muted)
                        IBIChart(face: report.faceIBI, second: report.secondIBI)
                            .frame(height: 160).padding(.top, 4)
                        HStack(spacing: 16) {
                            legend("Face", color: Theme.face)
                            legend(word.capitalized, color: Theme.heartA)
                        }
                    }
                }
            }
            .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 16)
        }
        .scrollIndicators(.hidden)
        .sheet(isPresented: $showDetails) { DetailsView(report: report) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            PrimaryButton(title: model.proof != nil ? "Done" : "Scan again") {
                if model.proof != nil { model.backToStart() }
                else if model.mode == .wearable { model.choose(.wearable) } else { model.begin() }
            }
            .padding(.horizontal, 20).padding(.top, 24).padding(.bottom, 8)
            .background(LinearGradient(stops: [.init(color: Theme.bg.opacity(0), location: 0),
                                               .init(color: Theme.bg, location: 0.35)],
                                       startPoint: .top, endPoint: .bottom).ignoresSafeArea())
        }
    }

    private func legend(_ title: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 5, height: 5)
            Text(title).font(.system(size: 12, weight: .regular)).foregroundStyle(Theme.muted)
        }
    }
}

struct IBIChart: View {
    let face: [Double]
    let second: [Double]

    /// Tight y range around the data (ms), so the beat-to-beat changes fill the chart.
    private var domain: ClosedRange<Double> {
        let all = (face + second).map { $0 * 1000 }
        guard let lo = all.min(), let hi = all.max() else { return 600...1000 }
        let pad = max(25, (hi - lo) * 0.15)
        return (lo - pad)...(hi + pad)
    }

    var body: some View {
        Chart {
            ForEach(Array(face.enumerated()), id: \.offset) { index, value in
                LineMark(x: .value("Beat", index), y: .value("ms", value * 1000), series: .value("Source", "Face"))
                    .interpolationMethod(.catmullRom)
                    .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                    .foregroundStyle(LinearGradient(colors: [Theme.face, Theme.wearable], startPoint: .top, endPoint: .bottom))
                PointMark(x: .value("Beat", index), y: .value("ms", value * 1000))
                    .foregroundStyle(Theme.face).symbolSize(22)
            }
            ForEach(Array(second.enumerated()), id: \.offset) { index, value in
                LineMark(x: .value("Beat", index), y: .value("ms", value * 1000), series: .value("Source", "Second"))
                    .interpolationMethod(.catmullRom)
                    .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                    .foregroundStyle(Theme.heart)
                PointMark(x: .value("Beat", index), y: .value("ms", value * 1000))
                    .foregroundStyle(Theme.heartA).symbolSize(22)
            }
        }
        .chartLegend(.hidden)
        .chartYScale(domain: domain)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine().foregroundStyle(Theme.card2)
                AxisValueLabel {
                    if let v = value.as(Double.self) { Text(verbatim: "\(Int(v))") }
                }
                .font(.system(size: 11, weight: .regular)).foregroundStyle(Theme.muted)
            }
        }
    }
}


/// "Under the hood": every layer of the decision, for demos and judges. Opened by a long press on
/// the result circle; the normal flow never shows it.
struct DetailsView: View {
    let report: AnalysisReport
    @Environment(\.dismiss) private var dismiss

    private var secondName: String { ResultCopy.secondWord(report.mode).capitalized }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text("Under the hood").font(.system(size: 28, weight: .bold))
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").font(.system(size: 15, weight: .semibold))
                            .frame(width: 36, height: 36).background(Theme.card, in: Circle())
                    }
                    .foregroundStyle(Theme.text)
                }
                Pill(text: report.isHuman ? "Verified · \(Int(report.confidence))%" : "Not verified · \(Int(report.confidence))%",
                     color: report.isHuman ? Theme.good : Theme.bad)

                MetricGrid(metrics: [
                    Metric(label: "Face", value: report.faceHR > 0 ? "\(Int(report.faceHR.rounded()))" : "—", unit: "bpm"),
                    Metric(label: secondName, value: report.secondHR > 0 ? "\(Int(report.secondHR.rounded()))" : "—", unit: "bpm"),
                    Metric(label: "Wave match", value: String(format: "%.2f", report.corr), unit: ""),
                    Metric(label: "Face depth", value: report.faceRelief.map { String(format: "%.0f", $0 * 1000) } ?? "—", unit: "mm"),
                ], columns: 2)

                Card {
                    Text("Two pulses, one heart?").font(.system(size: 20, weight: .semibold))
                    Text(String(format: "Last 10 s. %@ shifted by %+.0f ms to line up.", secondName, -report.lag * 1000))
                        .font(.system(size: 13)).foregroundStyle(Theme.muted)
                    WavesChart(report: report).frame(height: 170)
                    HStack(spacing: 16) {
                        legend("Face", Theme.face)
                        legend(secondName, Theme.heartA)
                    }
                }

                Card {
                    Text("Checks").font(.system(size: 20, weight: .semibold))
                    ForEach(report.checks) { c in
                        row(ok: c.passed, title: c.name + (c.blocking ? "" : " (bonus)"), detail: c.detail, soft: !c.blocking)
                    }
                }

                if !report.challenges.isEmpty {
                    Card {
                        Text("Random challenges").font(.system(size: 20, weight: .semibold))
                        Text("Triggered at random moments: a recording can't know when.")
                            .font(.system(size: 13)).foregroundStyle(Theme.muted)
                        ForEach(Array(report.challenges.enumerated()), id: \.offset) { _, c in
                            row(ok: c.detected, title: c.label,
                                detail: (c.delay.map { String(format: "reacted after %.0f ms · ", $0 * 1000) } ?? "")
                                    + String(format: "strength %.2f", c.strength), soft: false)
                        }
                    }
                }
            }
            .padding(20)
        }
        .background(Theme.bg.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private func row(ok: Bool, title: String, detail: String, soft: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(ok ? Theme.good : (soft ? Theme.muted : Theme.bad))
                .font(.system(size: 18))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15, weight: .medium))
                Text(detail).font(.system(size: 12)).foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func legend(_ title: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(title).font(.system(size: 12)).foregroundStyle(Theme.muted)
        }
    }
}

/// Face and second pulse waves over the last 10 s, the second shifted by the measured lag.
struct WavesChart: View {
    let report: AnalysisReport

    private struct P: Identifiable { let id: Int; let t: Double; let v: Double; let s: String }

    private var points: [P] {
        let fs = report.fs > 0 ? report.fs : 30
        let n = min(report.faceWave.count, report.secondWave.count)
        let m = min(n, Int(10 * fs))
        guard m > 10 else { return [] }
        let lagN = Int((report.lag * fs).rounded())
        var out: [P] = []
        for i in (n - m)..<n {
            let t = Double(i - (n - m)) / fs
            out.append(P(id: i, t: t, v: report.faceWave[i], s: "Face"))
            let j = i + lagN
            if j >= 0 && j < report.secondWave.count {
                out.append(P(id: n + i, t: t, v: report.secondWave[j], s: "Second"))
            }
        }
        return out
    }

    var body: some View {
        Chart(points) { p in
            LineMark(x: .value("s", p.t), y: .value("v", p.v), series: .value("src", p.s))
                .interpolationMethod(.catmullRom)
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
                .foregroundStyle(p.s == "Face" ? Theme.face : Theme.heartA)
        }
        .chartLegend(.hidden)
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
    }
}
