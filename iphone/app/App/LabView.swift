import SwiftUI

/// 에어드롭의 통로로 탭과 잇는 길을 실제 기기에서 재 보는 화면. 시키는 쪽은 탭의 ‘히든링크 실험’ 앱이다.
@MainActor
final class LabModel: ObservableObject {
    @Published private(set) var log = ""
    /// 실험 화면이 열려 있는 동안만 켜 둔다.
    @Published var isOn = false {
        didSet {
            guard isOn != oldValue else { return }
            isOn ? start() : stop()
        }
    }

    /// AirDrop으로 보낼 시험 파일을 고르는 창이 떠 있는가.
    @Published var isSharing = false {
        didSet {
            guard isSharing != oldValue else { return }
            add(isSharing ? "시험 파일을 보내는 창을 엶" : "시험 파일을 보내는 창을 닫음")
            network?.setSharing(isSharing)
        }
    }

    static let testFile = FileManager.default.temporaryDirectory.appendingPathComponent("hiddenlink-test.zip")
    private static let testFileSize = 100_000_000
    private static let beatInterval = 5.0

    private let keepAlive = KeepAlive()
    private var network: LabNetwork?
    private var observers: [NSObjectProtocol] = []
    private var screenWasKeptOn = false
    private var heart: Timer?
    private var lastBeat = Date()
    private var lastPower = ""
    private var lastSent: [String: LabNetwork.Sent] = [:]
    /// 화면이 꺼지거나 다른 앱으로 간 때를 탭의 기록과 맞춰 본다.
    private static let moments: [(Notification.Name, String)] = [
        (UIApplication.didEnterBackgroundNotification, "화면에서 내려감"),
        (UIApplication.willEnterForegroundNotification, "화면으로 돌아옴"),
        (UIApplication.protectedDataWillBecomeUnavailableNotification, "아이폰이 잠김"),
    ]
    private let clock: DateFormatter = {
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm:ss"
        return clock
    }()

    private func start() {
        add("켬, \(ProcessInfo.processInfo.operatingSystemVersionString), 저전력 모드 \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "켜짐" : "꺼짐")")
        add("인터페이스: " + LabModel.interfaces())
        keepAlive.start()
        startNetwork()
        for (name, text) in Self.moments {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.add(text) }
            })
        }
        screenWasKeptOn = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        UIDevice.current.isBatteryMonitoringEnabled = true
        (lastBeat, lastPower, lastSent) = (Date(), "", LabNetwork.sent())
        beat()
        let heart = Timer(timeInterval: Self.beatInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.beat() }
        }
        RunLoop.main.add(heart, forMode: .common)
        self.heart = heart
        if CommandLine.arguments.contains("-share") { shareTestFile() }  // 시험할 때만
    }

    private func startNetwork() {
        network = LabNetwork { [weak self] line in
            DispatchQueue.main.async { [weak self] in self?.add(line) }
        }
        network?.setSharing(isSharing)
        network?.start()
    }

    /// 5초마다 앱이 멈춰 있지는 않았는지, 무엇으로 켜져 있는지, 어느 통로로 얼마나 나가는지 적는다. 탭이 잰 속도와 견주어 본다.
    private func beat() {
        let now = Date()
        let passed = now.timeIntervalSince(lastBeat)
        lastBeat = now
        if passed > Self.beatInterval + 3 {
            add("앱이 \(Int(passed))초 동안 멈춰 있었음")
            network?.stop()
            startNetwork()
        }
        let power = Self.power()
        if power != lastPower { add("전원: \(power)") }
        lastPower = power
        let sent = LabNetwork.sent()
        for (name, one) in sent.sorted(by: { $0.key < $1.key }) {
            guard passed > 1, let before = lastSent[name] else { continue }
            let bytes = one.bytes &- before.bytes
            guard bytes > (isSharing ? 100_000 : 1_000_000) else { continue }
            let speed = String(format: "%.1f", Double(bytes) * 8 / passed / 1_000_000)
            add("\(name)로 나감: \(speed)Mbit/s, 실패 \(one.failures &- before.failures)개")
        }
        lastSent = sent
    }

    private static func power() -> String {
        switch UIDevice.current.batteryState {
        case .unplugged: return "배터리"
        case .charging, .full: return "충전기"
        default: return "모름"
        }
    }

    func shareTestFile() {
        var content = Data(count: Self.testFileSize)
        content.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }  // 압축되지 않는 내용이라야 속도를 잴 수 있다.
        do {
            try content.write(to: Self.testFile)
            isSharing = true
        } catch {
            add("시험 파일을 만들지 못함: \(error.localizedDescription)")
        }
    }

    func sharingDidEnd(_ activity: UIActivity.ActivityType?, _ isCompleted: Bool, _ error: Error?) {
        add("보내기 끝: \(activity?.rawValue ?? "고르지 않음"), \(isCompleted ? "마침" : "마치지 않음")\(error.map { ", \($0.localizedDescription)" } ?? "")")
        isSharing = false
    }

    private func stop() {
        heart?.invalidate()
        heart = nil
        UIDevice.current.isBatteryMonitoringEnabled = false
        network?.stop()
        network = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        keepAlive.stop()
        UIApplication.shared.isIdleTimerDisabled = screenWasKeptOn
        add("끔")
    }

    private func add(_ line: String) {
        log += "\(clock.string(from: Date())) \(line)\n"
    }

    /// 이름만 적는다. 이 기록은 사람이 복사해 남에게 보낸다.
    private static func interfaces() -> String {
        var names: [String] = []
        for address in InterfaceAddress.all() where !names.contains(address.name) { names.append(address.name) }
        return names.joined(separator: " ")
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    var onEnd: (UIActivity.ActivityType?, Bool, Error?) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let sheet = UIActivityViewController(activityItems: [LabModel.testFile], applicationActivities: nil)
        sheet.completionWithItemsHandler = { activity, isCompleted, _, error in onEnd(activity, isCompleted, error) }
        return sheet
    }

    func updateUIViewController(_ sheet: UIActivityViewController, context: Context) {}
}

struct LabView: View {
    @ObservedObject var model: LabModel

    var body: some View {
        Form {
            Section {
                Text("탭의 ‘히든링크 실험’ 앱(0.2)에서 시험하는 동안 이 화면을 띄워 두세요. 로컬 네트워크를 써도 되는지 물으면 허용해 주세요.")
            }
            Section {
                Button("시험 파일 보내기") { model.shareTestFile() }
            } footer: {
                Text("시험 ②에서 씁니다. 창이 뜨면 AirDrop을 눌러 두고, 탭에서 소리가 난 뒤에 탭을 고릅니다.")
            }
            Section {
                Button("기록 복사하기") { UIPasteboard.general.string = model.log }
                Text(verbatim: model.log)
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
            } header: {
                Text("기록")
            } footer: {
                Text("다 마치면 이 기록도 탭의 결과와 함께 보내 주세요.")
            }
        }
        .sheet(isPresented: $model.isSharing) {
            ShareSheet(onEnd: model.sharingDidEnd).presentationDetents([.medium, .large])
        }
        .onAppear { model.isOn = true }
        .onDisappear {  // 잠그거나 다른 앱으로 가는 것으로는 불리지 않지만, 보내는 창이 화면을 다 가리면 불릴 수 있다.
            if !model.isSharing { model.isOn = false }
        }
        .navigationTitle("와이파이 없는 연결 실험")
        .navigationBarTitleDisplayMode(.inline)
    }
}
