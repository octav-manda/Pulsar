import AVFoundation
import CoreImage.CIFilterBuiltins
import PulseCore
import SwiftUI

/// Full-screen scanner for a website's "Verify with Pulsar" code.
struct QRScanView: View {
    @EnvironmentObject var model: AppModel
    @State private var denied = false
    @State private var wrongCode = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if !denied {
                QRCameraView { text in
                    if model.didScanQR(text) { return true }
                    wrongCode = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { wrongCode = false }
                    return false
                }
                .ignoresSafeArea()
                RoundedRectangle(cornerRadius: 28).strokeBorder(.white.opacity(0.9), lineWidth: 3)
                    .frame(width: 250, height: 250)
            }
            VStack(spacing: 0) {
                HStack {
                    CircleButton(systemName: "xmark") { model.cancelQRScan() }
                    Spacer()
                }
                Spacer()
                VStack(spacing: 8) {
                    Text(denied ? "Camera access is off" : wrongCode ? "That's not a Pulsar code" : "Scan the website's code")
                        .font(.system(size: 22, weight: .semibold))
                    Text(denied ? "Allow it in Settings → Pulsar." : "Point the camera at the QR code on the computer screen.")
                        .font(.system(size: 15)).foregroundStyle(.white.opacity(0.7)).multilineTextAlignment(.center)
                }
                .padding(20).frame(maxWidth: .infinity)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 22))
            }
            .foregroundStyle(.white).padding(.horizontal, 20).padding(.vertical, 12)
        }
        .task { denied = !(await AVCaptureDevice.requestAccess(for: .video)) }
    }
}

/// Back camera + AVFoundation's QR detector. `onCode` returns true to stop scanning.
struct QRCameraView: UIViewRepresentable {
    let onCode: (String) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.previewLayer.session = context.coordinator.session
        v.previewLayer.videoGravity = .resizeAspectFill
        context.coordinator.start()
        return v
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}

    static func dismantleUIView(_ uiView: PreviewView, coordinator: Coordinator) { coordinator.stop() }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
        let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "pulsar.qr")
        private let onCode: (String) -> Bool
        private var done = false
        private var lastBad = ""

        init(onCode: @escaping (String) -> Bool) { self.onCode = onCode }

        func start() {
            queue.async { [self] in
                guard let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                      let input = try? AVCaptureDeviceInput(device: dev), session.canAddInput(input) else {
                    Log.error("qr: back camera unavailable"); return
                }
                session.beginConfiguration()
                session.addInput(input)
                let out = AVCaptureMetadataOutput()
                if session.canAddOutput(out) {
                    session.addOutput(out)
                    out.setMetadataObjectsDelegate(self, queue: .main)
                    out.metadataObjectTypes = [.qr]
                }
                session.commitConfiguration()
                session.startRunning()
            }
        }

        func stop() { queue.async { [session] in session.stopRunning() } }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !done, let text = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue, text != lastBad else { return }
            if MainActor.assumeIsolated({ onCode(text) }) {
                done = true
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                stop()
            } else {
                lastBad = text
            }
        }
    }
}

/// Crisp QR image for the proof (black on white, no smoothing).
enum QRImage {
    static func make(_ text: String) -> UIImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)),
              let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
