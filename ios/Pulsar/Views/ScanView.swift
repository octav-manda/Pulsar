import AVFoundation
import SwiftUI

struct ScanView: View {
    @EnvironmentObject var model: AppModel

    private var subtitle: String {
        switch model.mode {
        case .finger: return "Face + finger"
        case .chest: return "Face + chest"
        case .wearable: return "Face + wearable"
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let diameter = min(260, geometry.size.width - 100, max(120, geometry.size.height - 450))
            VStack(spacing: 12) {
                ReportHeader(title: "Scan", subtitle: subtitle,
                             leading: HeaderButton(systemName: "xmark") { model.cancel() })
                Spacer(minLength: 0)
                ZStack {
                    Circle().stroke(Theme.card, lineWidth: 8)
                    ProgressRing(progress: min(1, max(0, model.progress)))
                        .animation(.linear(duration: 0.1), value: model.progress)
                    preview.frame(width: diameter, height: diameter).clipShape(Circle())
                }
                .frame(width: diameter + 36, height: diameter + 36)
                .accessibilityLabel("Scan progress, \(Int(model.progress * 100)) percent")

                HStack(spacing: 8) {
                    StatusChip(label: "Face", ok: model.live.faceOK)
                    StatusChip(label: model.secondName, ok: model.live.secondOK)
                }
                VStack(spacing: 6) {
                    Text(model.prompt).font(.system(size: 24, weight: .bold)).tracking(-0.3)
                        .multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity).frame(height: 58)
                    Text(model.tip).font(.system(size: 15, weight: .regular)).foregroundStyle(Theme.muted)
                        .multilineTextAlignment(.center).lineLimit(3).minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity).frame(height: 54, alignment: .top)
                }
                .animation(.easeInOut(duration: 0.2), value: model.prompt)
                Spacer(minLength: 0)
                VStack(spacing: 8) {
                    if model.phase == .measuring {
                        MetricGrid(metrics: [
                            Metric(label: "Heart rate", value: (model.live.secondHR ?? model.live.faceHR).map(String.init) ?? "—", unit: "bpm"),
                            Metric(label: "Time left", value: "\(model.secondsLeft)", unit: "s")
                        ], columns: 2)
                        LivePulseWave(samples: model.live.secondWave).frame(height: 44)
                    }
                }
                .frame(height: 104, alignment: .top)
            }
            .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 16)
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }

    @ViewBuilder private var preview: some View {
        if let layer = model.camera?.frontPreview {
            CameraPreview(layer: layer)
        } else {
            ZStack {
                Theme.card
                Image(systemName: "person.crop.circle")
                    .font(.system(size: 72, weight: .ultraLight)).foregroundStyle(Theme.faint)
            }
        }
    }
}

/// Hosts an AVCaptureVideoPreviewLayer, keeping its bounds in sync with SwiftUI.
struct CameraPreview: UIViewRepresentable {
    let layer: AVCaptureVideoPreviewLayer

    final class Host: UIView {
        var preview: AVCaptureVideoPreviewLayer? {
            didSet {
                oldValue?.removeFromSuperlayer()
                if let preview { layer.addSublayer(preview) }
                setNeedsLayout()
            }
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            preview?.frame = bounds
        }
    }

    func makeUIView(context: Context) -> Host {
        let view = Host()
        view.backgroundColor = .black
        view.preview = layer
        return view
    }

    func updateUIView(_ view: Host, context: Context) {
        if view.preview !== layer { view.preview = layer }
    }
}

/// Gradient arc whose colours span only the drawn part, so the start cap never picks up the end colour.
private struct ProgressRing: View, Animatable {
    var progress: Double
    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        GeometryReader { geo in
            let r = min(geo.size.width, geo.size.height) / 2
            ZStack {
                Circle().trim(from: 0, to: progress)
                    .stroke(AngularGradient(colors: [Theme.face, Theme.heartA, Theme.heartB], center: .center,
                                            startAngle: .degrees(0), endAngle: .degrees(max(1, 360 * progress))),
                            style: StrokeStyle(lineWidth: 8, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                if progress > 0.001 {
                    Circle().fill(Theme.face).frame(width: 8, height: 8)
                        .position(x: geo.size.width / 2, y: geo.size.height / 2 - r)
                }
            }
        }
    }
}

struct LivePulseWave: View {
    let samples: [Double]
    var body: some View {
        Canvas { context, size in
            guard samples.count > 2 else { return }
            // A small moving average keeps the preview calm without affecting the signal analysis.
            let smoothed = samples.indices.map { index -> Double in
                let lower = max(0, index - 2), upper = min(samples.count - 1, index + 2)
                return samples[lower...upper].reduce(0, +) / Double(upper - lower + 1)
            }
            let center = smoothed.reduce(0, +) / Double(smoothed.count)
            let peak = max(1e-9, smoothed.map { abs($0 - center) }.max() ?? 1)
            let points = smoothed.enumerated().map { index, sample in
                CGPoint(x: size.width * Double(index) / Double(smoothed.count - 1),
                        y: size.height * (0.5 - (sample - center) / peak * 0.32))
            }
            var path = Path()
            path.move(to: points[0])
            for index in 1..<points.count {
                let previous = points[index - 1], point = points[index]
                let midpoint = CGPoint(x: (previous.x + point.x) / 2, y: (previous.y + point.y) / 2)
                path.addQuadCurve(to: midpoint, control: previous)
            }
            if let last = points.last { path.addLine(to: last) }
            context.stroke(path, with: .linearGradient(Gradient(colors: [Theme.heartA, Theme.heartB]),
                                                       startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)),
                           style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
        .accessibilityHidden(true)
    }
}
