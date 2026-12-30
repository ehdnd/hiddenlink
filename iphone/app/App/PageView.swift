import SwiftUI

/// 첫 화면 위에 여는 것.
enum Page: Identifiable {
    case settings
    case check

    var id: Self { self }
}

struct PageView: View {
    let page: Page
    let model: AppModel

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                switch page {
                case .settings: SettingsView(model: model)
                case .check: CheckView(model: model)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("닫기")
                }
            }
        }
        .presentationDetents([.large])
    }
}
