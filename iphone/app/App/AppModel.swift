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

    /// USB나 블루투스로 개인용 핫스팟을 나눠 쓰는 탭도 받는다. 케이블로 앱에 바로 오는 것은 언제나 받는다.
    @Published var acceptsTethering: Bool {
        didSet {
            defaults.set(acceptsTethering, forKey: Key.acceptsTethering)
            server.changeEntrance(to: acceptsTethering ? .tethering : .wifiAndCable)
        }
    }

    var glance: Glance { status.glance(in: surroundings) }

    /// 앱을 켜자마자 열 화면. 화면을 찍어 볼 때만 있다.
    var firstPage: Page? { isChecking ? .check : options.settings ? .settings : nil }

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
        /// 1.8까지 쓴 "acceptsTethering"은 케이블을 쓰려고 켠 것일 수 있어 물려받지 않는다.
        static let acceptsTethering = "acceptsHotspot"
    }

    private let defaults = UserDefaults.standard
    private let options = LaunchOptions(Array(CommandLine.arguments.dropFirst()))
    private let server: SocksServer
    private let keepAlive = KeepAlive()

    private var tabletWatch = TabletWatch()
    private var settling: Task<Void, Never>?
    private var losing: Task<Void, Never>?

    init() {
        let savedCode = defaults.string(forKey: Key.code).flatMap { PairingCode.isValid($0) ? $0 : nil }
        let code = savedCode ?? PairingCode.generate()
        if savedCode == nil { defaults.set(code, forKey: Key.code) }

        var configuration = ServerConfiguration(code: options.code ?? code)
        configuration.port = options.port ?? configuration.port
        let acceptsTethering = options.tethering || defaults.bool(forKey: Key.acceptsTethering)
        configuration.entrance = options.anyEgress ? .anywhere : acceptsTethering ? .tethering : .wifiAndCable
        configuration.cellularOnly = !options.anyEgress
        configuration.cellularAlias = options.cellularAlias
        configuration.linkAlias = options.linkAlias
        self.code = configuration.code
        server = SocksServer(configuration: configuration)
        keepsScreenOn = defaults.bool(forKey: Key.keepsScreenOn)
        self.acceptsTethering = acceptsTethering

        if let sample = options.sample.flatMap(Sample.init) {
            status = sample.status
            surroundings = sample.surroundings
            isOn = status.listener != .stopped
            isChecking = options.check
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
        report = nil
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
        // 셀룰러의 첫 답은 조금 늦게 온다. 그동안 ‘셀룰러 없음’이라고 하지 않는다.
        surroundings.isSettling = true
        settling = later(2) { $0.surroundings.isSettling = false }
        keepAlive.start()
        updateIdleTimer()
    }

    private func turnOff() {
        isOn = false
        settling?.cancel()
        losing?.cancel()
        // 서버가 멈췄다는 소식을 기다리지 않는다. 그사이 옛 상태가 다른 말로 잠깐 보인다.
        status = ServerStatus()
        surroundings = Surroundings()
        server.stop()
        keepAlive.stop()
        updateIdleTimer()
        tabletWatch = TabletWatch()
        Notice.tabletLost.withdraw()
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = isOn && keepsScreenOn
    }

    /// 잠시 뒤에 한다. 그전에 취소하면 하지 않는다.
    private func later(_ seconds: Double, _ change: @escaping @MainActor (AppModel) -> Void) -> Task<Void, Never> {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            if let self, !Task.isCancelled { change(self) }
        }
    }

    /// 셀룰러가 사라져도 바로 돌아오면 말하지 않는다.
    private func watchCellular(from old: ServerStatus, to status: ServerStatus) {
        if status.hasLostCellular(since: old) {
            surroundings.hasJustLostCellular = true
            losing?.cancel()
            losing = later(1.2) { $0.surroundings.hasJustLostCellular = false }
        } else if surroundings.hasJustLostCellular && status.cellular != .unavailable {
            surroundings.hasJustLostCellular = false
            losing?.cancel()
        }
    }

    private func statusDidChange(to status: ServerStatus) {
        // 끈 뒤에 늦게 온 소식은 버린다.
        guard isOn else { return }
        watchCellular(from: self.status, to: status)
        self.status = status
        let wasLost = tabletWatch.isLost
        tabletWatch.see(status)
        guard tabletWatch.isLost != wasLost else { return }
        if tabletWatch.isLost {
            // 잠깐 끊겼다 바로 돌아오는 경우에는 알리지 않는다.
            Notice.tabletLost.post(after: 5, acceptsTethering: acceptsTethering)
        } else {
            Notice.tabletLost.withdraw()
        }
    }
}
