import UIKit

/// 에어드롭 통로를 켜 둔 동안 일어난 일을 시험 기록에 적는다. 이 통로가 실제로 어떻게 구는지는 이 기록으로만 알 수 있다.
@MainActor
final class TrialDiary {
    private static let moments: [(Notification.Name, String)] = [
        (UIApplication.didEnterBackgroundNotification, "앱이 화면에서 내려감"),
        (UIApplication.willEnterForegroundNotification, "앱이 화면으로 돌아옴"),
        (UIApplication.protectedDataWillBecomeUnavailableNotification, "iPhone이 잠김"),
        (UIApplication.protectedDataDidBecomeAvailableNotification, "iPhone의 잠금이 풀림"),
        (UIApplication.willTerminateNotification, "앱이 끝남"),
    ]

    private let log = TrialLog(file: URL.documentsDirectory.appendingPathComponent("trial.log"))
    private var watch = TrialWatch()
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?
    private var minutes = 0

    var hasText: Bool { log.exists }
    var text: String { log.text }

    /// event는 적기 시작한 까닭이다.
    func start(_ event: String) {
        guard timer == nil else { return }
        let info = Bundle.main.infoDictionary
        let version = [info?["CFBundleShortVersionString"], info?["CFBundleVersion"]].map { $0 as? String ?? "?" }.joined(separator: " 빌드 ")
        let day = Date().formatted(date: .numeric, time: .omitted)
        log.add("==== \(day) \(event). 히든링크 \(version), iOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        watch = TrialWatch()
        observers = Self.moments.map { name, text in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.add(text) }
            }
        }
        UIDevice.current.isBatteryMonitoringEnabled = true
        minutes = 0
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.minuteDidPass() }
        }
        addBattery()
    }

    func stop() {
        guard timer != nil else { return }
        if let line = watch.minuteDidPass() { add(line) }
        addBattery()
        add("에어드롭 통로를 끔")
        timer?.invalidate()
        timer = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        UIDevice.current.isBatteryMonitoringEnabled = false
    }

    /// 에어드롭 통로를 켜 두지 않았으면 적지 않는다.
    func add(_ line: String) {
        if timer != nil { log.add(line) }
    }

    func see(_ status: ServerStatus) {
        if timer != nil { watch.see(status).forEach(add) }
    }

    private func minuteDidPass() {
        minutes += 1
        if let line = watch.minuteDidPass() { add(line) }
        if minutes.isMultiple(of: 10) { addBattery() }
    }

    private func addBattery() {
        let device = UIDevice.current
        let power: String
        switch device.batteryState {
        case .charging, .full: power = "충전 중"
        case .unplugged: power = "충전하지 않음"
        default: power = "충전 여부 모름"
        }
        let level = device.batteryLevel < 0 ? "모름" : "\(Int((device.batteryLevel * 100).rounded()))%"
        add("배터리 \(level), \(power)\(ProcessInfo.processInfo.isLowPowerModeEnabled ? ", 저전력 모드" : "")")
    }
}
