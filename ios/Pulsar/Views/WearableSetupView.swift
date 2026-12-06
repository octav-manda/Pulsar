import SwiftUI

struct WearableSetupView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        if let wearable = model.wearable { SensorSetup(w: wearable) }
    }
}

private struct SensorSetup: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var w: WearableManager

    /// Bluetooth problems reported by the manager (off, not allowed, connection failed or dropped).
    private var problem: String? {
        let prefixes = ["Bluetooth is off", "Pulsar can't", "Bluetooth isn't", "Couldn't connect", "The sensor disconnected"]
        return w.connectedName == nil && prefixes.contains(where: w.status.hasPrefix) ? w.status : nil
    }

    private var status: String {
        if let problem { return problem }
        if w.contact == false { return "Make sure the strap is snug and touching skin." }
        if w.connectedName != nil {
            if w.hasRR { return "Receiving beats. You're ready." }
            return w.lastBPM == nil ? "Connected. Waiting for data…" : "This sensor doesn't send beat-to-beat data."
        }
        return w.devices.isEmpty ? "Searching for sensors nearby…" : "Tap your sensor to connect."
    }

    private var warning: Bool { problem != nil || w.contact == false || (w.connectedName != nil && !w.hasRR && w.lastBPM != nil) }

    var body: some View {
        VStack(spacing: 24) {
            ReportHeader(title: "Connect sensor", leading: HeaderButton(systemName: "chevron.left") {
                w.stopScan()
                model.backToStart()
            })
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Headline("Pair your heart-rate strap")
                    if problem == nil || !w.devices.isEmpty {
                        Card {
                            VStack(spacing: 16) {
                                if let name = w.connectedName {
                                    sensorRow(name: name, rssi: w.devices.first(where: { $0.name == name })?.rssi ?? 0, connected: true)
                                }
                                ForEach(w.devices.filter { $0.name != w.connectedName }) { device in
                                    Button { w.connect(device.id) } label: {
                                        sensorRow(name: device.name, rssi: device.rssi, connected: false)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(PressOpacityStyle())
                                }
                                if w.devices.isEmpty && w.connectedName == nil && problem == nil {
                                    HStack(spacing: 12) {
                                        ProgressView().tint(Theme.muted)
                                        Text("Searching…").font(.system(size: 17, weight: .semibold))
                                        Spacer()
                                    }
                                    .padding(.vertical, 12)
                                }
                            }
                        }
                    }
                    Text(status).font(.system(size: 14, weight: .regular))
                        .foregroundStyle(warning ? Theme.accent : Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .scrollIndicators(.hidden)
            PrimaryButton(title: "Continue", enabled: w.hasRR) { model.begin() }
        }
        .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 20)
        .onAppear { w.startScan() }
        .onDisappear { w.stopScan() }
    }

    private func sensorRow(name: String, rssi: Int, connected: Bool) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Text(name).font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                if connected, let bpm = w.lastBPM {
                    Text("\(bpm) bpm").font(.system(size: 21, weight: .semibold)).foregroundStyle(Theme.heart)
                }
            }
            Spacer(minLength: 8)
            Image(systemName: "cellularbars", variableValue: rssi == 0 ? 1 : min(1, max(0.15, Double(rssi + 100) / 60)))
                .font(.system(size: 19, weight: .medium)).foregroundStyle(Theme.muted)
                .accessibilityLabel("Signal strength")
            if connected {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 22, weight: .medium)).foregroundStyle(Theme.good)
            }
        }
        .padding(.vertical, 6)
    }
}
