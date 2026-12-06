import PulseCore
import SwiftUI

struct HomeView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        GeometryReader { geometry in
            let irisSize = min(geometry.size.width - 120, 300, max(140, geometry.size.height * 0.34))
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 7) {
                        Image(systemName: "waveform.path.ecg").font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.heart)
                        Text("pulsar").font(.system(size: 20, weight: .bold))
                        Spacer()
                        Button { model.startQRScan() } label: {
                            Label("Website", systemImage: "qrcode.viewfinder")
                                .font(.system(size: 14, weight: .semibold))
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .background(Theme.card, in: Capsule())
                        }
                        .buttonStyle(PressOpacityStyle())
                        .accessibilityLabel("Scan a website's QR code")
                    }
                    .padding(.bottom, 20)

                    if let site = model.webChallenge?.site {
                        HStack(spacing: 12) {
                            Image(systemName: "desktopcomputer").font(.system(size: 18, weight: .medium))
                                .foregroundStyle(Theme.good).frame(width: 40, height: 40)
                                .background(Theme.good.opacity(0.18), in: Circle())
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(site) is waiting").font(.system(size: 16, weight: .semibold))
                                Text("Pick a method below to prove you're human.")
                                    .font(.system(size: 13)).foregroundStyle(Theme.muted)
                            }
                            Spacer(minLength: 0)
                            Button { model.clearChallenge() } label: {
                                Image(systemName: "xmark").font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.muted)
                                    .frame(width: 30, height: 30)
                            }
                            .accessibilityLabel("Cancel website sign-in")
                        }
                        .padding(14)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Theme.good.opacity(0.5), lineWidth: 1))
                        .padding(.bottom, 16)
                    }

                    (Text("Prove you're human\n").font(.system(size: 34, weight: .light)) +
                     Text("with your heartbeat.").font(.system(size: 34, weight: .bold)))
                        .tracking(-0.8).lineSpacing(-2)
                        .fixedSize(horizontal: false, vertical: true)
                        .minimumScaleFactor(0.85)
                        .accessibilityAddTraits(.isHeader)

                    Spacer(minLength: 12)
                    IrisView(report: nil)
                        .background {
                            Circle().fill(RadialGradient(colors: [Theme.wearable.opacity(0.2), .clear],
                                                         center: .center, startRadius: 10, endRadius: irisSize * 0.6))
                                .blur(radius: 18).padding(-20)
                        }
                        .frame(width: irisSize, height: irisSize)
                        .frame(maxWidth: .infinity)
                    Spacer(minLength: 12)

                    Card {
                        VStack(spacing: 0) {
                            method(.finger, title: "Finger", subtitle: CaptureEngine.multiCamSupported ? "Front + back camera" : "Not supported on this iPhone",
                                   symbol: "hand.point.up.left.fill", color: Theme.finger, enabled: CaptureEngine.multiCamSupported)
                            divider
                            method(.chest, title: "Chest", subtitle: "Microphone on your chest", symbol: "stethoscope", color: Theme.chest)
                            divider
                            method(.wearable, title: "Wearable", subtitle: "Bluetooth heart-rate strap", symbol: "applewatch", color: Theme.wearable)
                        }
                    }
                    Label("Runs on your device. Nothing is stored.", systemImage: "lock.fill")
                        .font(.system(size: 13, weight: .regular)).foregroundStyle(Theme.muted)
                        .frame(maxWidth: .infinity).padding(.top, 20)
                }
                .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 12)
                .frame(minHeight: geometry.size.height, alignment: .top)
            }
            .scrollIndicators(.hidden)
        }
    }

    private var divider: some View { Rectangle().fill(Theme.card2).frame(height: 0.5).padding(.leading, 52) }

    private func method(_ mode: SecondMode, title: String, subtitle: String, symbol: String, color: Color, enabled: Bool = true) -> some View {
        Button { model.choose(mode) } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.system(size: 19, weight: .medium)).foregroundStyle(color)
                    .frame(width: 40, height: 40).background(color.opacity(0.2), in: Circle())
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(title).font(.system(size: 17, weight: .semibold))
                        if mode == .finger && enabled { Pill(text: "Recommended", color: Theme.good) }
                    }
                    Text(subtitle).font(.system(size: 14, weight: .regular)).foregroundStyle(Theme.muted)
                        .lineLimit(1).minimumScaleFactor(0.85)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.muted)
            }
            .foregroundStyle(Theme.text).padding(.vertical, 10).contentShape(Rectangle())
        }
        .buttonStyle(PressOpacityStyle()).disabled(!enabled).opacity(enabled ? 1 : 0.4)
    }
}
