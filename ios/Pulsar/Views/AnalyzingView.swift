import SwiftUI

struct AnalyzingView: View {
    var body: some View {
        VStack(spacing: 24) {
            Image(systemName: "heart.fill").font(.system(size: 64, weight: .regular))
                .foregroundStyle(Theme.heart)
                .phaseAnimator([false, true]) { heart, expanded in
                    heart.scaleEffect(expanded ? 1.08 : 0.94)
                } animation: { _ in
                    .easeInOut(duration: 0.5)
                }
            Text("Comparing heartbeats…").font(.system(size: 17, weight: .semibold))
        }
    }
}
