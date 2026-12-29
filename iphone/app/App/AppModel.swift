import Combine
import UIKit

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var isOn = false
    @Published private(set) var status = ServerStatus()
    @Published private(set) var code: String
    @Published private var surroundings = Surroundings()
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

    var glance: Glance { status.glance(in: surroundings) }

    /// 화면을 찍어 볼 때 설정부터 연다.
    var showsSettingsFirst: Bool { options.settings }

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
        static let hasLinked = "hasLinked"
    }

    private let defaults = UserDefaults.standard
    private let options = LaunchOptions(Array(CommandLine.arguments.dropFirst()))
    private let server: SocksServer
    private let keepAlive = KeepAlive()

    private var tabletWatch = TabletWatch()
    private var settling: Task<Void, Never>?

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

        surroundings.hasLinked = defaults.bool(forKey: Key.hasLinked)

        if let sample = options.sample.flatMap(Sample.init) {
            status = sample.status
            surroundings = sample.surroundings
            isOn = status.listener != .stopped
            return
        }
        server.onStatus = { [weak self] status in
            DispatchQueue.main.async { [weak self] in self?.statusDidChange(to: status) }
        }
        keepAlive.onChange = { [weak self] in self?.surroundings.worksInBackground = $0 }
    }

    /// 지난번에 켜 둔 채로 앱이 종료되었다면 다시 켠다.
    func restore() {
        if options.landscape {
            let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
            scene?.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
        }
        guard options.sample == nil else { return }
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
        surroundings.hasFreshCode = isOn
        defaults.set(code, forKey: Key.code)
        server.changeCode(to: code)
    }

    private func turnOn() {
        guard !isOn else { return }
        isOn = true
        server.start()
        // 셀룰러의 첫 답은 조금 늦게 온다. 그동안 ‘셀룰러 없음’이라고 하지 않는다.
        surroundings.isSettling = true
        settling = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled { self?.surroundings.isSettling = false }
        }
        keepAlive.start()
        updateIdleTimer()
    }

    private func turnOff() {
        isOn = false
        settling?.cancel()
        surroundings = Surroundings(hasLinked: surroundings.hasLinked)
        server.stop()
        keepAlive.stop()
        updateIdleTimer()
        tabletWatch = TabletWatch()
        Notice.tabletLost.withdraw()
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = isOn && keepsScreenOn
    }

    private func statusDidChange(to status: ServerStatus) {
        self.status = status
        guard isOn else { return }
        if status.tablet == .connected {
            surroundings.hasFreshCode = false
            if !status.isOnCable && !surroundings.hasLinked {
                surroundings.hasLinked = true
                defaults.set(true, forKey: Key.hasLinked)
            }
        }
        let wasLost = tabletWatch.isLost
        tabletWatch.see(status)
        guard tabletWatch.isLost != wasLost else { return }
        if tabletWatch.isLost {
            // 잠깐 끊겼다 바로 돌아오는 경우에는 알리지 않는다.
            Notice.tabletLost.post(after: 5)
        } else {
            Notice.tabletLost.withdraw()
        }
    }
}
