import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel

    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .largeTitle) private var codeSize: CGFloat = 54
    @State private var isConfirmingNewCode = false
    @StateObject private var lab = LabModel()

    var body: some View {
        NavigationStack {
            Form {
                powerSection
                codeSection
                if model.isOn {
                    statusSection
                }
                checkSection
                helpSection
                tetheringSection
                screenSection
                Section {
                    NavigationLink("와이파이 없는 연결 실험") { LabView(model: lab) }
                }
            }
            .navigationTitle("히든링크")
        }
        .onAppear { model.restore() }
    }

    private var powerSection: some View {
        Section {
            Toggle(isOn: $model.isSwitchedOn) {
                Text("탭에 인터넷 나눠 주기")
                    .font(.headline)
            }
            summaryRow
            if model.isOn && model.status.cellular == .denied {
                Button("설정 열기") {
                    if let settings = URL(string: UIApplication.openSettingsURLString) { openURL(settings) }
                }
            }
            if model.isOn && !model.worksInBackground {
                Label("지금은 이 화면을 켜 두어야 합니다. 통화 중이라면 끝난 뒤 저절로 풀립니다.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        }
    }

    private var summaryRow: some View {
        let summary = model.status.summary
        return Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(summary.title)
                    .font(.headline)
                Text(summary.advice)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: summary.mood.symbol)
                .foregroundStyle(summary.mood.color)
        }
        .accessibilityElement(children: .combine)
    }

    private var codeSection: some View {
        Section {
            Text(verbatim: "\(model.code.prefix(3)) \(model.code.suffix(3))")
                .font(.system(size: codeSize, weight: .bold, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.3)
                .frame(maxWidth: .infinity)
                .accessibilityLabel(model.code.map { String($0) }.joined(separator: " "))
            Button("코드 새로 만들기") { isConfirmingNewCode = true }
                .confirmationDialog("코드를 새로 만들까요?", isPresented: $isConfirmingNewCode, titleVisibility: .visible) {
                    Button("새로 만들기", role: .destructive) { model.makeNewCode() }
                } message: {
                    Text("지금 연결된 탭은 끊기고, 탭 앱에 새 코드를 입력해야 합니다.")
                }
        } header: {
            Text("탭에 입력할 코드")
        }
    }

    private var statusSection: some View {
        Section {
            LabeledContent(model.acceptsTethering ? "주소" : "Wi-Fi 주소", value: model.status.linkText)
            LabeledContent("셀룰러 인터넷", value: model.status.cellularText)
            LabeledContent("연결", value: model.status.connectionsText)
            LabeledContent("속도", value: model.status.speedText)
                .monospacedDigit()
        } header: {
            Text("상태")
        }
    }

    private var checkSection: some View {
        Section {
            Button(model.isChecking ? "검사하고 있습니다" : "셀룰러 검사하기") { model.check() }
                .disabled(model.isChecking)
            if let report = model.report {
                Text(verbatim: report)
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
                Button("결과 복사하기") { UIPasteboard.general.string = report }
            }
        } footer: {
            Text("탭에 ‘셀룰러 인터넷 없음’이 나올 때 씁니다. 설정에서 Wi-Fi를 끄고 한 번, 탭의 Wi-Fi에 연결하고 한 번 눌러 결과를 견줘 보세요. 7초쯤 걸리고, IP 주소와 연결 코드는 적지 않습니다.")
        }
    }

    private var helpSection: some View {
        Section {
            Label("개인용 핫스팟은 끄고, 탭 앱의 QR 코드를 카메라로 찍어 Wi-Fi에 연결합니다. ‘인터넷 연결 없음’이라고 나와도 정상입니다.",
                  systemImage: "1.circle.fill")
            Label("맨 위 스위치를 켭니다.", systemImage: "2.circle.fill")
            Label("탭 앱이 코드를 물으면 여섯 자리 숫자를 입력합니다.", systemImage: "3.circle.fill")
        } header: {
            Text("사용 방법")
        }
    }

    private var tetheringSection: some View {
        Section {
            Toggle("USB와 블루투스로도 받기", isOn: $model.acceptsTethering)
        } footer: {
            Text("USB 케이블이나 블루투스로 이어진 탭도 받습니다. Wi-Fi로 쓸 때는 꺼 둡니다.")
        }
    }

    private var screenSection: some View {
        Section {
            Toggle("화면 켜두기", isOn: $model.keepsScreenOn)
        } footer: {
            Text("화면이 꺼진 뒤 연결이 끊기면 이 스위치를 켜고 충전기를 연결해 주세요.")
        }
    }
}

private extension StatusSummary.Mood {
    var symbol: String {
        switch self {
        case .off: return "power.circle"
        case .waiting: return "hourglass"
        case .problem: return "exclamationmark.triangle.fill"
        case .good: return "checkmark.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .off, .waiting: return .secondary
        case .problem: return .orange
        case .good: return .green
        }
    }
}
