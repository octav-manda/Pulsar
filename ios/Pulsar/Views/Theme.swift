import SwiftUI

enum Theme {
    // Neutrals adapt to the colour scheme: the app is dark, but the scan screen runs light so the
    // screen lights the face like a ring light (much better pulse signal in dim rooms).
    static let bg = Color(dark: 0x000000, light: 0xFFFFFF)
    static let card = Color(dark: 0x1C1C1E, light: 0xF2F2F7)
    static let card2 = Color(dark: 0x2C2C2E, light: 0xE5E5EA)
    static let text = Color(dark: 0xFFFFFF, light: 0x000000)
    static let muted = Color(dark: 0x8E8E93, light: 0x6C6C70)
    static let faint = Color(dark: 0x48484A, light: 0xC7C7CC)
    static let heartA = Color(hex: 0xFF375F)
    static let heartB = Color(hex: 0xFF9F0A)
    static let heart = LinearGradient(colors: [heartA, heartB], startPoint: .topLeading, endPoint: .bottomTrailing)
    static let face = Color(hex: 0x64D2FF)
    static let good = Color(hex: 0x30D158)
    static let bad = Color(hex: 0xFF453A)
    static let accent = Color(hex: 0xFF9F0A)
    static let finger = heartA
    static let chest = Color(hex: 0xBF5AF2)
    static let wearable = Color(hex: 0x0A84FF)
}

private extension Color {
    init(dark: UInt32, light: UInt32) {
        func ui(_ hex: UInt32) -> UIColor {
            UIColor(red: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                    blue: CGFloat(hex & 255) / 255, alpha: 1)
        }
        self.init(uiColor: UIColor { $0.userInterfaceStyle == .light ? ui(light) : ui(dark) })
    }

    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 255) / 255,
                  green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255)
    }
}

struct HeaderButton {
    let systemName: String
    let action: () -> Void
}

struct ReportHeader: View {
    let title: String
    var subtitle: String? = nil
    var leading: HeaderButton? = nil
    var trailing: HeaderButton? = nil

    var body: some View {
        HStack(spacing: 12) {
            slot(leading)
            VStack(spacing: 4) {
                Text(title).font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.text)
                if let subtitle {
                    Text(subtitle).font(.system(size: 13, weight: .regular)).foregroundStyle(Theme.muted)
                }
            }
            .frame(maxWidth: .infinity)
            .multilineTextAlignment(.center)
            slot(trailing)
        }
        .frame(minHeight: 44)
    }

    @ViewBuilder private func slot(_ button: HeaderButton?) -> some View {
        if let button {
            CircleButton(systemName: button.systemName, action: button.action)
        } else {
            Color.clear.frame(width: 36, height: 36).accessibilityHidden(true)
        }
    }
}

struct PressOpacityStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.65 : 1)
    }
}

struct CircleButton: View {
    let systemName: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.text)
                .frame(width: 36, height: 36)
                .background(Theme.card, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(PressOpacityStyle())
        .accessibilityLabel(systemName == "xmark" ? "Close" : "Back")
    }
}

struct PrimaryButton: View {
    let title: String
    var enabled = true
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 17, weight: .semibold))
                .foregroundStyle(enabled ? Color.black : Theme.muted)
                .frame(maxWidth: .infinity).frame(height: 56)
                .background(enabled ? Color.white : Theme.card2, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(PressOpacityStyle())
        .disabled(!enabled)
    }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

struct Metric: View {
    let label: String
    let value: String
    var unit: String = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label.uppercased()).font(.system(size: 12, weight: .semibold))
                .tracking(0.6).foregroundStyle(Theme.muted).lineLimit(1).minimumScaleFactor(0.8)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value).font(.system(size: 21, weight: .semibold)).monospacedDigit()
                if !unit.isEmpty { Text(unit).font(.system(size: 15, weight: .medium)) }
            }
            .foregroundStyle(Theme.text).lineLimit(1).minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MetricGrid: View {
    let metrics: [Metric]
    var columns = 2
    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: max(1, columns)),
                  alignment: .leading, spacing: 16) {
            ForEach(metrics.indices, id: \.self) { metrics[$0] }
        }
    }
}

struct Pill: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text.uppercased()).font(.system(size: 11, weight: .bold)).tracking(0.8)
            .foregroundStyle(color).padding(.horizontal, 10).padding(.vertical, 5)
            .background(color.opacity(0.18), in: Capsule()).fixedSize()
    }
}

struct StatusChip: View {
    let label: String
    let ok: Bool
    var body: some View {
        HStack(spacing: 7) {
            Circle().fill(ok ? Theme.good : Theme.faint).frame(width: 8, height: 8)
            Text(label).font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.text)
        }
        .padding(.horizontal, 12).padding(.vertical, 7).background(Theme.card, in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label), \(ok ? "ready" : "waiting")")
    }
}

struct Headline: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 27, weight: .bold)).tracking(-0.3).lineSpacing(-2)
            .foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
