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

    /// 에어드롭 통로로 이을 탭. 그 탭의 QR 코드를 찍고 사용자가 받아들여야 생긴다.
    @Published private(set) var tablet: PairedTablet?
    @Published var usesAirDrop: Bool {
        didSet {
            defaults.set(usesAirDrop, forKey: Key.usesAirDrop)
            server.changeTablet(to: usesAirDrop ? tablet : nil)
            if usesAirDrop { return diary.start("에어드롭 통로를 켬") }
            // 서버가 끊으면서 남기는 말까지 적는다.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
                if !usesAirDrop { diary.stop() }
            }
        }
    }
    @Published var isAskingToPair = false
    /// 짝을 지을지 물어볼 탭. 잘못된 링크로 열렸으면 nil.
    private(set) var candidate: PairedTablet?
    /// 마지막으로 고른 사진에 짝을 지을 수 있는 QR 코드가 없었다.
    @Published private(set) var photoHadNoCode = false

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
        static let tablet = "pairedTablet"
        static let usesAirDrop = "usesAirDrop"
    }

    private let defaults = UserDefaults.standard
    private let options = LaunchOptions(Array(CommandLine.arguments.dropFirst()))
    private let server: SocksServer
    private let keepAlive = KeepAlive()
    private let diary = TrialDiary()
    private let airDropWindow = AirDropWindow()

    private var tabletWatch = TabletWatch()
    /// 에어드롭 창을 열려고 할 때의 status.airDropProofs.
    private var proofsBeforeWindow = 0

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
        let tablet = options.tablet ?? defaults.string(forKey: Key.tablet).flatMap { PairedTablet($0) }
        let usesAirDrop = options.tablet != nil || defaults.bool(forKey: Key.usesAirDrop)
        configuration.tablet = usesAirDrop ? tablet : nil
        self.code = configuration.code
        server = SocksServer(configuration: configuration)
        keepsScreenOn = defaults.bool(forKey: Key.keepsScreenOn)
        self.acceptsTethering = acceptsTethering
        self.tablet = tablet
        self.usesAirDrop = usesAirDrop

        server.onStatus = { [weak self] status in
            DispatchQueue.main.async { [weak self] in self?.statusDidChange(to: status) }
        }
        server.onNote = { [weak self] line in
            DispatchQueue.main.async { [weak self] in self?.diary.add(line) }
        }
        keepAlive.onChange = { [weak self] works in
            guard let self, works != self.worksInBackground else { return }
            worksInBackground = works
            diary.add(works ? "소리 없는 재생이 돌아옴" : "소리 없는 재생이 막힘")
        }
        airDropWindow.onNote = { [weak self] in self?.diary.add($0) }
    }

    /// 지난번에 켜 둔 채로 앱이 종료되었다면 다시 켠다.
    func restore() {
        if usesAirDrop { diary.start("앱을 엶") }
        if options.autostart || defaults.bool(forKey: Key.isOn) { turnOn() }
        if options.check { check() }
        if let photo = options.photo { Task { await pair(withPhoto: FileManager.default.contents(atPath: photo)) } }
        if options.window { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.openAirDropWindow() } }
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

    // MARK: 에어드롭 통로

    /// 이런 링크는 아무 웹페이지나 열 수 있으므로 반드시 물어보고 나서 짝을 짓는다.
    func open(_ url: URL) {
        airDropWindow.close { [self] in
            candidate = PairedTablet(url.absoluteString)
            isAskingToPair = true
        }
    }

    func pair(with tablet: PairedTablet) {
        self.tablet = tablet
        defaults.set(tablet.text, forKey: Key.tablet)
        photoHadNoCode = false
        usesAirDrop = true
        diary.add("탭과 짝을 지음")
        isSwitchedOn = true
    }

    /// 카메라를 쓸 수 없을 때, 탭 화면을 캡처한 사진으로 짝을 짓는다. 사용자가 직접 고른 사진이라 다시 묻지 않는다.
    func pair(withPhoto photo: Data?) async {
        if let photo, let tablet = await QrPhoto.tablet(in: photo) {
            pair(with: tablet)
        } else {
            photoHadNoCode = true
        }
    }

    func unpair() {
        usesAirDrop = false
        tablet = nil
        defaults.removeObject(forKey: Key.tablet)
    }

    func openAirDropWindow() {
        proofsBeforeWindow = status.airDropProofs
        airDropWindow.open(onOpen: { [weak self] in
            guard let self else { return }
            diary.add("에어드롭 창이 열림")
            updateIdleTimer()
            closeAirDropWindowIfLinked()  // 창이 뜨는 사이에 이어졌을 수 있다.
        }, onClose: { [weak self] in
            self?.diary.add("에어드롭 창이 닫힘")
            self?.updateIdleTimer()
        })
    }

    /// 이어지고 나면 창은 할 일이 없다. 끊긴 것을 아직 몰라서 이어져 있다고 나올 때 창을 열었을 수도 있으니, 그 뒤로 확인한 것만 믿는다.
    private func closeAirDropWindowIfLinked() {
        if status.airDrop == .open && status.airDropProofs > proofsBeforeWindow { airDropWindow.close() }
    }

    func lookForTabletAgain() {
        server.lookForTabletAgain()
    }

    var hasTrialLog: Bool { diary.hasText }
    var trialLog: String { diary.text }

    private func turnOn() {
        guard !isOn else { return }
        isOn = true
        diary.add("탭에 인터넷 나눠 주기를 켬")
        server.start()
        keepAlive.start()
        updateIdleTimer()
    }

    private func turnOff() {
        isOn = false
        diary.add("탭에 인터넷 나눠 주기를 끔")
        server.stop()
        keepAlive.stop()
        updateIdleTimer()
        tabletWatch = TabletWatch()
        withdrawNotices()
    }

    private func withdrawNotices() {
        Notice.tabletLost.withdraw()
        Notice.airDropLost.withdraw()
    }

    private func updateIdleTimer() {
        // 에어드롭 창은 손대지 않고 기다리는 창이라, 그대로 두면 그사이에 화면이 꺼진다.
        UIApplication.shared.isIdleTimerDisabled = isOn && (keepsScreenOn || airDropWindow.isOpen)
    }

    private func statusDidChange(to status: ServerStatus) {
        self.status = status
        closeAirDropWindowIfLinked()
        diary.see(status)
        guard isOn else { return }
        let wasLost = tabletWatch.lost
        tabletWatch.see(status)
        guard tabletWatch.lost != wasLost else { return }
        // 잠깐 끊겼다 바로 돌아오는 경우에는 알리지 않는다.
        switch tabletWatch.lost {
        case .airDrop: Notice.airDropLost.post(after: 10)
        case .network: Notice.tabletLost.post(after: 5)
        case .cable, nil: withdrawNotices()
        }
    }
}
