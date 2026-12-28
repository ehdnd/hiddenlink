import Combine
import UIKit

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var isOn = false
    @Published private(set) var status = ServerStatus()
    @Published private(set) var code: String
    /// false면 화면을 떠나는 순간 iOS가 서버를 멈출 수 있다.
    @Published private(set) var worksInBackground = true
    /// 셀룰러 검사의 결과.
    @Published private(set) var report: String?
    @Published private(set) var isChecking = false
    @Published var keepsScreenOn: Bool {
        didSet {
            defaults.set(keepsScreenOn, forKey: Key.keepsScreenOn)
            updateIdleTimer()
        }
    }

    /// USB나 블루투스로 이어진 탭도 받는다.
    @Published var acceptsTethering: Bool {
        didSet {
            defaults.set(acceptsTethering, forKey: Key.acceptsTethering)
            server.changeEntrance(to: acceptsTethering ? .wifiAndTethering : .wifi)
        }
    }

    /// 화면의 스위치.
    var isSwitchedOn: Bool {
        get { isOn }
        set {
            defaults.set(newValue, forKey: Key.isOn)
            if newValue {
                Notice.askPermission()
                turnOn()
            } else {
                turnOff()
            }
        }
    }

    private enum Key {
        static let isOn = "isOn"
        static let code = "pairingCode"
        static let keepsScreenOn = "keepsScreenOn"
        static let acceptsTethering = "acceptsTethering"
    }

    private let defaults = UserDefaults.standard
    private let options = LaunchOptions(Array(CommandLine.arguments.dropFirst()))
    private let server: SocksServer
    private let keepAlive = KeepAlive()

    /// 탭이 연결되어 있을 때 이 iPhone의 주소. 다른 Wi-Fi로 옮겨 간 것도 탭과 끊긴 것으로 본다. 케이블로 온 탭은 주소와 상관이 없어 적지 않는다.
    private var addressForTablet: String?
    private var tabletIsLost = false

    init() {
        let savedCode = defaults.string(forKey: Key.code).flatMap { PairingCode.isValid($0) ? $0 : nil }
        let code = savedCode ?? PairingCode.generate()
        if savedCode == nil { defaults.set(code, forKey: Key.code) }

        var configuration = ServerConfiguration(code: options.code ?? code)
        configuration.port = options.port ?? configuration.port
        let acceptsTethering = options.tethering || defaults.bool(forKey: Key.acceptsTethering)
        configuration.entrance = options.anyEgress ? .anywhere : acceptsTethering ? .wifiAndTethering : .wifi
        configuration.cellularOnly = !options.anyEgress
        configuration.cellularAlias = options.cellularAlias
        configuration.linkAlias = options.linkAlias
        self.code = configuration.code
        server = SocksServer(configuration: configuration)
        keepsScreenOn = defaults.bool(forKey: Key.keepsScreenOn)
        self.acceptsTethering = acceptsTethering

        server.onStatus = { [weak self] status in
            DispatchQueue.main.async { [weak self] in self?.statusDidChange(to: status) }
        }
        keepAlive.onChange = { [weak self] in self?.worksInBackground = $0 }
    }

    /// 지난번에 켜 둔 채로 앱이 종료되었다면 다시 켠다.
    func restore() {
        if options.autostart || defaults.bool(forKey: Key.isOn) { turnOn() }
        if options.check { check() }
    }

    func check() {
        guard !isChecking else { return }
        isChecking = true
        CellularCheck.run(alias: options.cellularAlias) { report in
            DispatchQueue.main.async { [weak self] in
                let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
                self?.report = "히든링크 \(version)\n\(report)"
                self?.isChecking = false
            }
        }
    }

    func makeNewCode() {
        code = PairingCode.generate()
        defaults.set(code, forKey: Key.code)
        server.changeCode(to: code)
    }

    private func turnOn() {
        guard !isOn else { return }
        isOn = true
        server.start()
        keepAlive.start()
        updateIdleTimer()
    }

    private func turnOff() {
        isOn = false
        server.stop()
        keepAlive.stop()
        updateIdleTimer()
        addressForTablet = nil
        tabletIsLost = false
        Notice.tabletLost.withdraw()
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = isOn && keepsScreenOn
    }

    private func statusDidChange(to status: ServerStatus) {
        self.status = status
        guard isOn else { return }
        if status.tablet == .connected { addressForTablet = status.isOnCable ? nil : status.linkAddress }
        let isLost = addressForTablet != nil && status.linkAddress != addressForTablet
        guard isLost != tabletIsLost else { return }
        tabletIsLost = isLost
        if isLost {
            // 잠깐 끊겼다 바로 돌아오는 경우에는 알리지 않는다.
            Notice.tabletLost.post(after: 5)
        } else {
            Notice.tabletLost.withdraw()
        }
    }
}
