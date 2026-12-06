import SwiftUI

struct FailView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 24) {
            ReportHeader(title: "Scan", leading: HeaderButton(systemName: "xmark") { model.backToStart() })
            Spacer()
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 44, weight: .regular)).foregroundStyle(Theme.accent)
                .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 12) {
                Headline("Can't start the scan")
                Text(model.failMessage).font(.system(size: 16, weight: .regular))
                    .foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            PrimaryButton(title: "Back") { model.backToStart() }
        }
        .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 20)
    }
}
