import PhotosUI
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel

    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .largeTitle) private var codeSize: CGFloat = 54
    @State private var isConfirmingNewCode = false
    @State private var isConfirmingUnpairing = false
    @State private var hasCopiedLog = false
    @State private var isScanning = false
    @State private var isChoosingPhoto = false
    @State private var photo: PhotosPickerItem?
    /// QR 코드를 찍거나 사진을 고르는 화면을 닫고 나서 열 링크.
    @State private var link: URL?

    var body: some View {
        NavigationStack {
            Form {
                powerSection
                if model.tablet != nil {
                    airDropSection
                }
                codeSection
                if model.isOn {
                    statusSection
                }
                checkSection
                helpSection
                if model.tablet == nil {
                    airDropSection
                }
                tetheringSection
                screenSection
            }
            .navigationTitle("히든링크")
        }
        .onAppear { model.restore() }
        .onOpenURL { url in
            guard isScanning || isChoosingPhoto else { return model.open(url) }
            link = url
            (isScanning, isChoosingPhoto) = (false, false)
        }
        .sheet(isPresented: $isScanning, onDismiss: openLink) {
            QrScanner { model.pair(with: $0) }
        }
        .photosPicker(isPresented: $isChoosingPhoto, selection: $photo, matching: .images)
        .onChange(of: isChoosingPhoto) { isChoosing in
            // 사진을 고르는 화면은 언제 다 닫혔는지 알려 주지 않는다.
            if !isChoosing { DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: openLink) }
        }
        .onChange(of: photo) { chosen in
            guard let chosen else { return }
            photo = nil  // 같은 사진을 다시 골라도 읽는다.
            Task { await model.pair(withPhoto: try? chosen.loadTransferable(type: Data.self)) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            model.lookForTabletAgain()
        }
        .alert(model.candidate == nil ? "짝을 지을 수 없습니다" : "이 탭과 짝을 지을까요?", isPresented: $model.isAskingToPair) {
            if let candidate = model.candidate {
                Button("짝 짓기") { model.pair(with: candidate) }
                Button("취소", role: .cancel) {}
            } else {
                Button("확인", role: .cancel) {}
            }
        } message: {
            Text(model.candidate == nil
                 ? "히든링크 탭 앱의 QR 코드가 아닙니다. 탭 앱에 나온 QR 코드를 다시 찍어 주세요."
                 : "방금 내 탭의 QR 코드를 읽었을 때만 받아들여 주세요. 짝을 지은 탭은 에어드롭 통로로 이 iPhone의 셀룰러 데이터를 씁니다.")
        }
    }

    private var powerSection: some View {
        Section {
            Toggle(isOn: $model.isSwitchedOn) {
                Text("탭에 인터넷 나눠 주기")
                    .font(.headline)
            }
            summaryRow
            if model.isOn && (model.status.cellular == .denied || model.status.airDrop == .denied) {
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

    private var airDropSection: some View {
        Section {
            Toggle("에어드롭 통로로 연결", isOn: $model.usesAirDrop)
                .disabled(model.tablet == nil)
            if model.isOn && model.usesAirDrop {
                LabeledContent("상태", value: model.status.airDropText)
                Button("에어드롭 창 열기") { model.openAirDropWindow() }
            }
            if model.tablet == nil || model.status.airDrop != .open {
                Button("QR 코드 찍기") { isScanning = true }
                Button("사진에서 QR 코드 읽기") { isChoosingPhoto = true }
            }
            if model.photoHadNoCode {
                Label("고른 사진에서 탭 앱의 QR 코드를 찾지 못했습니다. QR 코드가 다 나오게 탭 화면을 캡처한 사진을 골라 주세요.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            if model.tablet != nil {
                Button("짝 지우기", role: .destructive) { isConfirmingUnpairing = true }
                    .confirmationDialog("탭과 맺은 짝을 지울까요?", isPresented: $isConfirmingUnpairing, titleVisibility: .visible) {
                        Button("짝 지우기", role: .destructive) { model.unpair() }
                    } message: {
                        Text("다시 쓰려면 탭 앱의 QR 코드를 다시 읽어야 합니다.")
                    }
            }
            if model.hasTrialLog {
                Button(hasCopiedLog ? "복사했습니다" : "시험 기록 복사하기") {
                    UIPasteboard.general.string = model.trialLog
                    hasCopiedLog = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { hasCopiedLog = false }
                }
            }
        } header: {
            Text("에어드롭 통로 (시험)")
        } footer: {
            Text(airDropAdvice)
        }
    }

    private var airDropAdvice: String {
        if model.tablet == nil {
            return "Wi-Fi 목록에 나오지 않는 무선으로 탭과 잇는 시험 기능입니다. 탭 앱에서 ‘에어드롭 통로 (시험)’을 고르고, 거기 나온 QR 코드를 ‘QR 코드 찍기’로 찍어 짝을 지어 주세요. iPhone의 카메라 앱으로 찍어도 됩니다. 카메라를 쓸 수 없으면 탭 화면을 캡처해 이 iPhone으로 보내고 ‘사진에서 QR 코드 읽기’로 고르세요."
        }
        if !model.isOn || !model.usesAirDrop {
            return "‘탭에 인터넷 나눠 주기’와 ‘에어드롭 통로로 연결’을 모두 켜면 ‘에어드롭 창 열기’가 나옵니다."
        }
        return "탭 앱에서 연결을 시작한 뒤 ‘에어드롭 창 열기’를 누르고 AirDrop을 고릅니다. 받을 기기는 고르지 않고 기다립니다. 연결되면 창이 저절로 닫힙니다. 시험을 마치면 ‘시험 기록 복사하기’를 눌러 보내 주세요."
    }

    private func openLink() {
        if let link { model.open(link) }
        link = nil
    }

    private var tetheringSection: some View {
        Section {
            Toggle("USB와 블루투스로도 받기", isOn: $model.acceptsTethering)
        } footer: {
            Text("USB 케이블이나 블루투스로 연결하는 다른 탭 앱을 쓸 때만 켭니다. 히든링크 탭 앱은 Wi-Fi로 연결하므로 꺼 둡니다.")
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
