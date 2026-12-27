import Foundation
import Network

/// 탭이 Wi-Fi로 들어와 셀룰러로 나가게 해 주는 SOCKS5 서버.
/// 상태는 모두 queue에서만 읽고 쓴다.
final class SocksServer: @unchecked Sendable {
    /// 상태가 달라질 때마다 서버 큐에서 불린다. start() 전에 정한다.
    var onStatus: (@Sendable (ServerStatus) -> Void)?

    private static let maximumSessions = 2048
    /// 수신이 이만큼 연달아 실패해야 화면에 알린다. 그전에는 조용히 다시 시도한다.
    private static let tolerableFailures = 3

    private let queue = DispatchQueue(label: "app.hiddenlink.server", qos: .userInitiated)
    private let egress: Egress
    private let traffic = Traffic()
    private var configuration: ServerConfiguration
    private var published = ServerStatus()

    private var timer: DispatchSourceTimer?
    private var lastTick = ContinuousClock.now
    private var monitors: [NWPathMonitor] = []
    private var cellular = ServerStatus.Cellular.unavailable
    private var cellularPath: NWPath?
    private var hasVpn = false
    private var wifi: WifiAddress?

    private var listener: NWListener?
    private var listenerState = ServerStatus.Listener.stopped
    private var listenerFailures = 0

    private var sessions: [ObjectIdentifier: SocksSession] = [:]
    private var codeGuard: CodeGuard
    private var lastCorrectCode: ContinuousClock.Instant?
    /// 코드가 맞지 않은 탭의 마지막 모습.
    private var lastAttempt: (tablet: ServerStatus.Tablet, time: ContinuousClock.Instant)?

    init(configuration: ServerConfiguration) {
        self.configuration = configuration
        codeGuard = CodeGuard(code: configuration.code)
        egress = Egress(cellularOnly: configuration.cellularOnly)
        raiseOpenFileLimit()
    }

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            listenerState = .opening
            lastTick = .now
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 1, leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.activate()
            self.timer = timer
            startMonitors()
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            monitors.forEach { $0.cancel() }
            monitors = []
            closeListener(as: .stopped)
            endSessions()
            wifi = nil
            cellular = .unavailable
            cellularPath = nil
            egress.detour = nil
            publish(.now)
        }
    }

    /// 옛 코드로 들어온 연결은 모두 끊는다.
    func changeCode(to code: String) {
        queue.async { [self] in
            codeGuard = CodeGuard(code: code)
            endSessions()
        }
    }

    private func tick() {
        let now = ContinuousClock.now
        // 1초마다 와야 할 차례가 크게 늦었다면 앱이 멈춰 있었던 것이다. 그사이 수신 소켓은 죽었을 수 있다.
        if now - lastTick > .seconds(5) { closeListener(as: .opening) }
        lastTick = now
        checkWifi()
        checkCellular()
        openListener()
        sessions.values.forEach { $0.tick(now) }
        traffic.measureSpeed(at: now)
        publish(now)
    }

    private func publish(_ now: ContinuousClock.Instant) {
        func isRecent(_ instant: ContinuousClock.Instant?) -> Bool {
            instant.map { now - $0 < .seconds(30) } ?? false
        }
        var status = ServerStatus()
        status.listener = listenerState
        status.port = listener?.port?.rawValue ?? configuration.port
        status.wifiAddress = wifi?.text
        status.cellular = cellular
        status.hasVpn = hasVpn
        status.connections = sessions.values.filter(\.isRelaying).count
        if status.connections > 0 || isRecent(lastCorrectCode) {
            status.tablet = .connected
        } else if let lastAttempt, isRecent(lastAttempt.time) {
            status.tablet = lastAttempt.tablet
        }
        status.up = traffic.up
        status.down = traffic.down
        status.upPerSecond = traffic.upPerSecond
        status.downPerSecond = traffic.downPerSecond
        guard status != published else { return }
        published = status
        onStatus?(status)
    }

    // MARK: 네트워크 변화

    private func startMonitors() {
        let cellular = configuration.cellularOnly
            ? NWPathMonitor(requiredInterfaceType: .cellular)
            : NWPathMonitor()
        cellular.pathUpdateHandler = { [weak self] path in self?.cellularDidChange(to: path) }
        // 라우터도 인터넷도 없는 Wi-Fi라서 경로 상태는 믿을 수 없다. 바뀌었다는 신호로만 쓴다.
        let wifi = NWPathMonitor(requiredInterfaceType: .wifi)
        wifi.pathUpdateHandler = { [weak self] _ in self?.wifiDidChange() }
        monitors = [cellular, wifi]
        monitors.forEach { $0.start(queue: queue) }
    }

    private func cellularDidChange(to path: NWPath) {
        guard timer != nil else { return }
        cellularPath = path
        checkCellular()
        publish(.now)
    }

    /// 시스템이 셀룰러 길을 주지 않는 동안에는 1초마다 직접 찾아본다. 그때는 바뀌었다는 알림도 믿을 수 없다.
    private func checkCellular() {
        guard let path = cellularPath else { return }
        hasVpn = InterfaceAddress.vpnName() != nil
        guard path.status == .unsatisfied else {
            // 시뮬레이터는 IPv4가 되는데도 둘 다 없다고 한다.
            let hasIPv4 = path.supportsIPv4 || !path.supportsIPv6
            let exit = path.availableInterfaces.first { !configuration.cellularOnly || $0.type == .cellular }
            egress.interface = path.status == .satisfied && hasIPv4 ? exit?.index : nil
            egress.detour = nil
            cellular = .available
            return
        }
        egress.interface = nil
        egress.detour = nil
        cellular = path.unsatisfiedReason == .cellularDenied ? .denied : .unavailable
        guard configuration.cellularOnly, cellular == .unavailable,
              let found = CellularInterface.all(alias: configuration.cellularAlias).first(where: \.hasRoute),
              let detour = found.nwInterface
        else { return }
        egress.interface = found.hasIPv4 ? found.index : nil
        egress.detour = detour
        cellular = .detour
    }

    private func wifiDidChange() {
        guard timer != nil else { return }
        checkWifi()
        openListener()
        publish(.now)
    }

    private func checkWifi() {
        let old = wifi
        wifi = WifiAddress.current(includingWired: !configuration.wifiOnly)
        guard configuration.wifiOnly else { return }
        egress.localSubnets = wifi?.subnets ?? []
        if wifi?.ipv4 != old?.ipv4 {
            // 옛 주소에 묶인 연결은 더는 쓸 수 없다.
            closeListener(as: .opening)
            endSessions()
        }
    }

    // MARK: 수신

    private func openListener() {
        guard listener == nil else { return }
        if configuration.wifiOnly {
            guard let wifi else {
                listenerState = .noWifi
                return
            }
            guard !wifi.isSelfAssigned else {
                listenerState = .noAddress
                return
            }
        }
        do {
            let listener = try makeListener()
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, listener === self.listener else { return }
                self.listenerDidChange(to: state)
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            listenerDidFail(error as? NWError)
        }
    }

    private func makeListener() throws -> NWListener {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        options.enableKeepalive = true
        options.keepaliveIdle = 60
        options.keepaliveInterval = 15
        options.keepaliveCount = 4
        let parameters = NWParameters(tls: nil, tcp: options)
        parameters.allowLocalEndpointReuse = true
        let port = NWEndpoint.Port(rawValue: configuration.port) ?? .any

        guard configuration.wifiOnly else { return try NWListener(using: parameters, on: port) }
        // 라우터가 없는 Wi-Fi에서는 종류만 지정한 수신이 .waiting에 머물 수 있다.
        // 그래서 실패할 때마다 Wi-Fi 주소에 직접 묶는 방법과 번갈아 시도한다.
        if !listenerFailures.isMultiple(of: 2), let wifi, let address = IPv4Address(Data(wifi.ipv4)) {
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(address), port: port)
            return try NWListener(using: parameters)
        }
        parameters.requiredInterfaceType = .wifi
        return try NWListener(using: parameters, on: port)
    }

    private func listenerDidChange(to state: NWListener.State) {
        switch state {
        case .ready:
            listenerFailures = 0
            listenerState = .open
        case .waiting(let error), .failed(let error):
            closeListener(as: listenerState)
            listenerDidFail(error)
        default:
            break
        }
        publish(.now)
    }

    /// 다시 여는 일은 다음 tick이 한다.
    private func listenerDidFail(_ error: NWError?) {
        listenerFailures += 1
        if listenerFailures < Self.tolerableFailures {
            listenerState = .opening
        } else if case .posix(let code)? = error {
            listenerState = .failed(code)
        } else {
            listenerState = .failed(nil)
        }
    }

    private func closeListener(as state: ServerStatus.Listener) {
        listener?.cancel()
        listener = nil
        listenerState = state
    }

    private func accept(_ connection: NWConnection) {
        // 수신을 닫은 뒤에도 이미 줄 서 있던 연결이 올 수 있다.
        guard listener != nil, sessions.count < Self.maximumSessions, isWelcome(connection.endpoint) else {
            return connection.cancel()
        }
        let session = SocksSession(client: connection, egress: egress, traffic: traffic, queue: queue, delegate: self)
        sessions[ObjectIdentifier(session)] = session
        session.start()
    }

    /// Wi-Fi 대역 안에 있는 상대만 받는다. 셀룰러로 들어온 연결은 여기서 걸러진다.
    private func isWelcome(_ peer: NWEndpoint) -> Bool {
        guard configuration.wifiOnly else { return true }
        guard let wifi, let address = peer.ipv4 else { return false }
        return wifi.subnets.contains { $0.contains(address) }
    }

    private func endSessions() {
        sessions.values.forEach { $0.end(broken: true) }
        lastCorrectCode = nil
        lastAttempt = nil
    }
}

extension SocksServer: SocksSessionDelegate {
    func session(from peer: NWEndpoint, tried code: [UInt8]) -> CodeGuard.Verdict {
        let verdict = codeGuard.judge(code, from: peer.ipv4 ?? [])
        switch verdict {
        case .right: lastCorrectCode = .now
        case .wrong: lastAttempt = (.wrongCode, .now)
        case .refused: lastAttempt = (.tooManyWrongCodes, .now)
        }
        return verdict
    }

    func sessionDidEnd(_ session: SocksSession) {
        sessions[ObjectIdentifier(session)] = nil
        guard session.isWaitingForCode else { return }
        // 코드를 틀린 탭도 새 코드를 기다리는 동안 이렇게 다녀간다. 그때는 틀렸다는 안내를 지우지 않는다.
        if let lastAttempt, lastAttempt.tablet != .withoutCode, .now - lastAttempt.time < .seconds(30) { return }
        lastAttempt = (.withoutCode, .now)
    }
}

private extension NWEndpoint {
    /// 이중 스택 소켓은 IPv4 주소를 ::ffff:1.2.3.4 꼴로 보여 주기도 한다.
    var ipv4: [UInt8]? {
        switch self {
        case .hostPort(.ipv4(let address), _): return Array(address.rawValue)
        case .hostPort(.ipv6(let address), _): return address.asIPv4.map { Array($0.rawValue) }
        default: return nil
        }
    }
}
