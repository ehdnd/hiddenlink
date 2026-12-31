import SwiftUI

/// 셀룰러 검사. 첫 화면에서 바로 열리면 검사가 이미 돌고 있다. 몇 초 걸리므로 도는 중인 것이 맨 위에 보여야 한다.
struct CheckView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            Section {
                Button { model.check() } label: {
                    HStack {
                        Text(model.isChecking ? "검사하는 중" : "검사하기")
                        Spacer()
                        // 목록 안에서는 없앴다가 다시 넣은 ProgressView가 안 보일 때가 있다.
                        ProgressView().opacity(model.isChecking ? 1 : 0)
                    }
                }
                .disabled(model.isChecking)
                if let report = model.report {
                    Button("결과 복사하기") { UIPasteboard.general.string = report }
                }
            } footer: {
                Text("Wi-Fi 끄고 한 번, 태블릿 Wi-Fi에 연결하고 한 번")
            }
            if let report = model.report {
                Section {
                    Text(verbatim: report)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                }
            }
        }
        .navigationTitle("셀룰러 검사")
        .navigationBarTitleDisplayMode(.inline)
    }
}
