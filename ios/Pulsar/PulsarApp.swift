import PulseCore
import SwiftUI

@main
struct PulsarApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .preferredColorScheme([.starting, .placing, .measuring].contains(model.phase) ? .light : .dark)
                .onOpenURL { model.handleURL($0) }
                .task(priority: .utility) {
                    let k = DeviceKey.shared
                    Log.info("proof key: \(k.kind) · fingerprint \(k.fingerprint) · public \(HumanProof.b64url(k.publicKey))")
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background { model.didEnterBackground() }
                }
                #if DEBUG
                .onAppear {
                    let args = ProcessInfo.processInfo.arguments
                    if args.contains("-demoResult") || args.contains("-demoReject") {
                        let human = args.contains("-demoResult")
                        model.report = DemoData.report(human: human)
                        model.token = human ? HumanToken.issue(confidence: model.report?.confidence ?? 0) : nil
                        model.reportDate = Date()
                        model.phase = .result
                    } else if args.contains("-demoScan") || args.contains("-demoPlacing") {
                        model.startDemoScan(placing: args.contains("-demoPlacing"))
                    } else if args.contains("-demoAnalyzing") {
                        model.phase = .analyzing
                    } else if args.contains("-demoFail") {
                        model.fail("Pulsar needs the camera to read your pulse. Allow access in Settings → Pulsar.")
                    } else if args.contains("-demoWearable") {
                        model.choose(.wearable)
                    }
                }
                #endif
        }
    }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel

    /// The scan screen is light: at full brightness the white screen lights the face.
    private var isScanning: Bool { [.starting, .placing, .measuring].contains(model.phase) }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            Group {
                switch model.phase {
                case .home: HomeView()
                case .qrScan: QRScanView()
                case .wearableSetup: WearableSetupView()
                case .starting, .placing, .measuring: ScanView()
                case .analyzing: AnalyzingView()
                case .result: ResultView()
                case .failed: FailView()
                }
            }
            .transition(.opacity)
            .animation(.easeInOut(duration: 0.25), value: model.phase)
        }
        .foregroundStyle(Theme.text)
        .environment(\.colorScheme, isScanning ? .light : .dark)
        .animation(.easeInOut(duration: 0.3), value: isScanning)
        // The challenge flash must appear instantly and above everything, so it is not animated.
        .overlay {
            if let color = model.flashColor {
                color.ignoresSafeArea().allowsHitTesting(false)
            }
        }
    }
}
