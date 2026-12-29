import SwiftUI

/// 매일은 보지 않는 것. 애플의 기본 목록 그대로 둔다.
struct SettingsView: View {
    @ObservedObject var model: AppModel

    @Environment(\.dismiss) private var dismiss
    @State private var isConfirmingNewCode = false

    var body: some View {
        NavigationStack {
            ScrollViewReader { list in form(list) }
            .navigationTitle("설정")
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

    private static let end = "end"

    private func form(_ list: ScrollViewProxy) -> some View {
        Form {
            Section {
                LabeledContent("코드") { Text(verbatim: "\(model.code.prefix(3)) \(model.code.suffix(3))").monospacedDigit() }
                    .accessibilityValue(model.code.map { String($0) }.joined(separator: " "))
                Button("코드 새로 만들기") { isConfirmingNewCode = true }
                    .confirmationDialog("이어진 태블릿은 끊깁니다", isPresented: $isConfirmingNewCode, titleVisibility: .visible) {
                        Button("새로 만들기", role: .destructive) { model.makeNewCode() }
                    }
            }
            Section {
                Toggle("개인용 핫스팟으로도 받기", isOn: $model.acceptsTethering)
            } footer: {
                Text("USB나 블루투스로 핫스팟을 나눌 때. 케이블은 켜지 않아도 받음")
            }
            Section {
                Toggle("화면 켜두기", isOn: $model.keepsScreenOn)
            } footer: {
                Text("화면을 끄면 연결이 끊길 때. 앱을 위로 밀어 종료하면 늘 끊김")
            }
            if model.isOn {
                Section {
                    LabeledContent("셀룰러", value: model.status.cellularText)
                    LabeledContent("주소", value: model.status.linkText)
                    LabeledContent("받기", value: model.status.downText)
                    LabeledContent("보내기", value: model.status.upText)
                }
                .monospacedDigit()
            }
            Section {
                Button(model.isChecking ? "검사하는 중" : "셀룰러 검사하기") { model.check() }
                    .disabled(model.isChecking)
                if let report = model.report {
                    Text(verbatim: report)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                    Button("결과 복사하기") { UIPasteboard.general.string = report }
                        .id(Self.end)
                }
            } footer: {
                Text("Wi-Fi 끄고 한 번, 태블릿 Wi-Fi에 연결하고 한 번")
            }
        }
        // 첫 화면에서 검사를 눌러 들어오면 결과가 화면 아래에 생긴다.
        .onChange(of: model.report) { _ in withAnimation { list.scrollTo(Self.end, anchor: .bottom) } }
    }
}
