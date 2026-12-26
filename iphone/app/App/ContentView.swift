import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel

    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .largeTitle) private var codeSize: CGFloat = 54
    @State private var isConfirmingNewCode = false

    var body: some View {
        NavigationStack {
            Form {
                powerSection
                codeSection
                if model.isOn {
                    statusSection
                }
                helpSection
                screenSection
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
            LabeledContent("Wi-Fi 주소", value: model.status.wifiText)
            LabeledContent("셀룰러 인터넷", value: model.status.cellularText)
            LabeledContent("연결", value: model.status.connectionsText)
            LabeledContent("속도", value: model.status.speedText)
                .monospacedDigit()
        } header: {
            Text("상태")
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

    private var screenSection: some View {
        Section {
            Toggle("화면 켜두기", isOn: $model.keepsScreenOn)
        } footer: {
            Text("화면이 꺼져도 작동합니다. 그래도 자주 끊기면 켜 두고 충전기를 연결해 주세요.")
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
