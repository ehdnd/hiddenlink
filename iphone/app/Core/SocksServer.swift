import Foundation
import Network

/// 탭이 Wi-Fi 같은 가까운 길로 들어와 셀룰러로 나가게 해 주는 SOCKS5 서버.
/// 상태는 모두 queue에서만 읽고 쓴다.
final class SocksServer: @unchecked Sendable {
    /// 상태가 달라질 때마다 서버 큐에서 불린다. start() 전에 정한다.
    var onStatus: (@Sendable (ServerStatus) -> Void)?
    /// 에어드롭 통로의 시험 기록에 남길 일. 서버 큐에서 불린다. start() 전에 정한다.
    var onNote: (@Sendable (String) -> Void)?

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
    /// 정말 답을 받은 방법의 이름.
    private var provenWay: String?
    private var failedTrials = 0
    private var isTrying = false
    /// 셀룰러가 정말 바뀔 때마다 커진다. 그전에 시작한 시험의 결과는 버린다.
    private var networkNumber = 0
    /// 지금 나가는 인터페이스의 이름. 시스템이 고른 길도 실제로는 이런 인터페이스 하나다.
    private var outgoing: String?
    /// 다음에 시험할 때. nil이면 바로 한다.
    private var nextTrial: ContinuousClock.Instant?
    /// 직접 연 UDP 소켓으로 답을 받은 인터페이스.
    private var provenUdpInterface: Int?
    private var failedUdpTrials = 0
    private var nextUdpTrial: ContinuousClock.Instant?
    private var udpTrial: UdpTrial?
    private var link: LinkAddress?

    private var listener: NWListener?
    private var listenerState = ServerStatus.Listener.stopped
    private var listenerFailures = 0

    private let airLink: AirLink

    private var sessions: [ObjectIdentifier: SocksSession] = [:]
    private var codeGuard: CodeGuard
    /// 탭이 마지막으로 들어온 때와 길.
    private var lastLogin: (time: ContinuousClock.Instant, way: TabletWay)?
    /// 코드가 맞지 않은 탭의 마지막 모습.
    private var lastAttempt: (tablet: ServerStatus.Tablet, time: ContinuousClock.Instant)?

    init(configuration: ServerConfiguration) {
        self.configuration = configuration
        codeGuard = CodeGuard(code: configuration.code)
        egress = Egress(cellularOnly: configuration.cellularOnly)
        airLink = AirLink(queue: queue)
        airLink.delegate = self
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
            if let tablet = configuration.tablet { airLink.start(with: tablet) }
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            monitors.forEach { $0.cancel() }
            monitors = []
            closeListener(as: .stopped)
            airLink.stop()
            endSessions(over: [.network, .cable, .airDrop])
            link = nil
            cellular = .unavailable
            cellularPath = nil
            provenWay = nil
            outgoing = nil
            forgetTrials()
            publish(.now)
        }
    }

    /// 옛 코드로 들어온 연결은 모두 끊는다.
    func changeCode(to code: String) {
        queue.async { [self] in
            codeGuard = CodeGuard(code: code)
            endSessions(over: [.network, .cable])
        }
    }

    /// 이미 이어진 탭은 끊긴다. 곧 다시 연결해 온다.
    func changeEntrance(to entrance: Entrance) {
        queue.async { [self] in
            guard configuration.entrance != entrance else { return }
            configuration.entrance = entrance
            guard timer != nil else { return }
            closeListener(as: .opening)
            endSessions(over: [.network, .cable])
            linkDidChange()
        }
    }

    /// 에어드롭 통로로 이을 탭을 바꾼다. nil이면 그 통로를 쓰지 않는다.
    func changeTablet(to tablet: PairedTablet?) {
        queue.async { [self] in
            // 짝이 아니라고 나온 뒤에 같은 코드를 다시 찍었으면 처음부터 다시 해 본다.
            guard configuration.tablet != tablet || airLink.state == .refused else { return }
            configuration.tablet = tablet
            guard timer != nil else { return }
            airLink.stop()
            endSessions(over: [.airDrop])
            if let tablet { airLink.start(with: tablet) }
            publish(.now)
        }
    }

    /// 사용자가 앱으로 돌아왔다. 탭을 찾지 못하고 있었으면 바로 다시 찾는다.
    func lookForTabletAgain() {
        queue.async { [self] in airLink.lookAgain() }
    }

    private func tick() {
        let now = ContinuousClock.now
        // 1초마다 와야 할 차례가 크게 늦었다면 앱이 멈춰 있었던 것이다. 그사이 소켓은 죽었을 수 있다.
        let pause = now - lastTick
        if pause > .seconds(5) {
            onNote?("앱이 \(pause.components.seconds)초 동안 멈춰 있었음")
            closeListener(as: .opening)
            airLink.restart()
        }
        lastTick = now
        checkLink()
        checkCellular()
        openListener()
        sessions.values.forEach { $0.tick(now) }
        airLink.tick(now, isInUse: isAirDropInUse)
        traffic.measureSpeed(at: now)
        publish(now)
    }

    private func publish(_ now: ContinuousClock.Instant) {
        func isRecent(_ instant: ContinuousClock.Instant) -> Bool { now - instant < .seconds(30) }
        var status = ServerStatus()
        status.listener = listenerState
        status.port = listener?.port?.rawValue ?? configuration.port
        status.linkAddress = link?.text
        status.acceptsTethering = configuration.entrance == .wifiAndTethering
        status.cellular = cellular
        status.hasVpn = hasVpn
        status.airDrop = isAirDropInUse ? .open : airLink.state
        status.airDropProofs = airLink.proofs
        let relaying = sessions.values.filter(\.isRelaying)
        status.connections = relaying.count
        var ways = Set(relaying.map(\.way))
        // 에어드롭 통로가 끊긴 것은 바로 안다. 그때는 조금 전에 들어왔던 탭도 없는 것이다.
        if let lastLogin, isRecent(lastLogin.time), lastLogin.way != .airDrop || status.airDrop == .open { ways.insert(lastLogin.way) }
        if !ways.isEmpty {
            status.tablet = .connected
            status.way = [.network, .airDrop, .cable].first(where: ways.contains)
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
        // 인터넷이 없는 Wi-Fi라서 경로 상태는 믿을 수 없다. 바뀌었다는 신호로만 쓴다.
        let wifi = NWPathMonitor(requiredInterfaceType: .wifi)
        wifi.pathUpdateHandler = { [weak self] _ in self?.linkDidChange() }
        monitors = [cellular, wifi]
        monitors.forEach { $0.start(queue: queue) }
    }

    private func cellularDidChange(to path: NWPath) {
        guard timer != nil else { return }
        // 신호 세기만 달라지거나 셀룰러가 잠들고 깰 때도 불린다. 정말 다른 길일 때만 처음부터 다시 시험한다.
        let old = cellularPath
        if (path.status == .unsatisfied) != (old?.status == .unsatisfied) || path.supportsIPv4 != old?.supportsIPv4
            || path.availableInterfaces != old?.availableInterfaces { forgetTrials() }
        cellularPath = path
        checkCellular()
        publish(.now)
    }

    /// 나갈 방법을 고른다. 시스템의 판단이 틀릴 수 있어서 1초마다 다시 보고, 답을 받아 본 방법만 된다고 말한다.
    private func checkCellular() {
        guard let path = cellularPath else { return }
        hasVpn = InterfaceAddress.vpnName() != nil
        let isOffered = path.status != .unsatisfied
        guard configuration.cellularOnly else {
            // 시뮬레이터는 IPv4가 되는데도 둘 다 없다고 한다.
            let hasIPv4 = path.supportsIPv4 || !path.supportsIPv6
            use(nil, through: nil, udpInterface: path.status == .satisfied && hasIPv4 ? path.availableInterfaces.first?.index : nil)
            egress.isUp = isOffered
            cellular = isOffered ? .available : .unavailable
            return
        }
        guard isOffered || path.unsatisfiedReason != .cellularDenied else {
            provenWay = nil
            use(.system, through: nil, udpInterface: nil)
            egress.isUp = false
            cellular = .denied
            return
        }

        let found = CellularInterface.all(alias: configuration.cellularAlias).filter(\.hasRoute)
        let isStillThere = provenWay == CellularWay.system.name ? isOffered : found.contains { $0.name == provenWay }
        if provenWay != nil && !isStillThere {
            provenWay = nil
            nextTrial = nil
        }

        let way: CellularWay
        let name: String?
        var udpInterface: Int?
        if let direct = found.first(where: { $0.name == provenWay }) ?? (isOffered ? nil : found.first) {
            way = CellularWay(interface: direct.nwInterface)
            name = direct.name
            udpInterface = direct.index
        } else {
            let offered = path.availableInterfaces.filter { $0.type == .cellular }
            way = .system
            name = (offered.first { $0.name == outgoing } ?? offered.first)?.name
            udpInterface = offered.first?.index
        }
        if !found.contains(where: { $0.index == udpInterface && $0.hasIPv4 }) { udpInterface = nil }
        use(way, through: name, udpInterface: udpInterface == provenUdpInterface ? udpInterface : nil)
        if let provenWay {
            cellular = provenWay == CellularWay.system.name ? .available : .detour
        } else {
            cellular = !isOffered ? .unavailable : failedTrials > 0 ? .silent : .available
        }
        egress.isUp = isOffered || provenWay != nil
        tryWays((isOffered ? [.system] : []) + found.compactMap { $0.nwInterface.map { CellularWay(interface: $0) } })
        if let udpInterface { tryUdp(through: udpInterface) }
    }

    private func forgetTrials() {
        networkNumber += 1
        failedTrials = 0
        nextTrial = nil
        udpTrial?.cancel()
        udpTrial = nil
        failedUdpTrials = 0
        nextUdpTrial = nil
        provenUdpInterface = nil
    }

    /// 나가는 인터페이스가 바뀌면 옛 인터페이스에 묶인 연결은 끊는다. 탭이 바로 다시 연결한다.
    /// 같은 인터페이스를 시스템이 고르느냐 직접 고르느냐만 바뀌었으면 그대로 둔다.
    private func use(_ way: CellularWay?, through name: String?, udpInterface: Int?) {
        egress.way = way
        egress.interface = udpInterface
        guard let name, name != outgoing else { return }
        if outgoing != nil { sessions.values.forEach { $0.end(broken: true) } }
        outgoing = name
    }

    /// 통하는 방법이 있으면 탭이 쓰는 동안 그것만 1분마다 다시 보고, 없으면 모두 해 본다.
    /// 탭이 없을 때는 다시 보지 않는다. 시험이 셀룰러를 깨우면 배터리가 닳는다.
    private func tryWays(_ ways: [CellularWay]) {
        let now = ContinuousClock.now
        guard !isTrying, !ways.isEmpty, nextTrial.map({ now >= $0 }) ?? true else { return }
        if provenWay != nil && published.tablet != .connected { return }
        isTrying = true
        let tested = provenWay
        let number = networkNumber
        CellularCheck.firstWorking(of: tested == nil ? ways : ways.filter { $0.name == tested }, on: queue) { [weak self] name in
            guard let self else { return }
            self.isTrying = false
            guard self.timer != nil else { return }
            guard number == self.networkNumber else { return self.checkCellular() }
            if let name {
                self.provenWay = name
                self.failedTrials = 0
            } else {
                self.failedTrials += 1
                // 큰 파일을 올리는 동안에는 답이 늦을 수 있어서 한 번은 봐준다.
                if self.failedTrials > 1 { self.provenWay = nil }
            }
            self.nextTrial = .now + .seconds(name != nil ? 60 : self.failedTrials > 10 ? 30 : 5)
            self.checkCellular()
            self.publish(.now)
        }
    }

    /// 셀룰러에 IPv4 주소가 있어도 통신사가 IPv6만 쓰면 UDP 소켓이 통하지 않을 수 있다. 네트워크가 바뀔 때마다 답을 받아 본다.
    /// 잠깐 신호가 약했던 것일 수도 있어서, 답이 없으면 점점 드물게 다시 한다.
    private func tryUdp(through interface: Int) {
        guard udpTrial == nil, provenUdpInterface != interface, provenWay != nil, published.tablet == .connected,
              nextUdpTrial.map({ .now >= $0 }) ?? true else { return }
        udpTrial = UdpTrial(interface: interface, queue: queue) { [weak self] isWorking in
            guard let self else { return }
            self.udpTrial = nil
            guard self.timer != nil else { return }
            guard isWorking else {
                self.nextUdpTrial = .now + .seconds(5 << min(self.failedUdpTrials, 6))
                self.failedUdpTrials += 1
                return
            }
            self.provenUdpInterface = interface
            self.checkCellular()
        }
    }

    private func linkDidChange() {
        guard timer != nil else { return }
        checkLink()
        openListener()
        publish(.now)
    }

    private func checkLink() {
        let old = link
        link = LinkAddress.current(through: configuration.entrance.kinds, alias: configuration.linkAlias)
        guard configuration.entrance != .anywhere else { return }
        egress.localSubnets = link?.subnets ?? []
        if link?.ipv4 != old?.ipv4 {
            // 옛 주소에 묶인 연결은 더는 쓸 수 없다. 케이블이나 에어드롭 통로로 온 연결은 주소와 상관이 없다.
            // 케이블로도 받는 수신은 주소에 묶지 않았으므로 닫지 않는다. 닫았다 열면 몇 초까지 접속이 거절될 수 있다.
            if configuration.entrance == .wifi { closeListener(as: .opening) }
            endSessions(over: [.network])
        }
    }

    // MARK: 수신

    private func openListener() {
        guard listener == nil else { return }
        // 케이블로도 받을 때는 이 iPhone에 주소가 없어도 연다.
        if configuration.entrance == .wifi {
            guard let link else {
                listenerState = .noLink
                return
            }
            guard !link.isSelfAssigned else {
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

        // 케이블로도 받을 때는 주소에도 네트워크의 종류에도 묶지 않는다. 그래야 네트워크가 하나도 없어도 열리고, 주소가 바뀌어도 그대로 쓴다.
        // 게다가 시스템은 개인용 핫스팟을 나눠 주는 쪽을 길로 치지 않는다. 누구를 받을지는 accept에서 가린다.
        guard configuration.entrance == .wifi else { return try NWListener(using: parameters, on: port) }
        // 인터넷이 없는 Wi-Fi에서는 종류만 지정한 수신이 .waiting에 머물 수 있다.
        // 그래서 실패할 때마다 이어진 길의 주소에 직접 묶는 방법과 번갈아 시도한다.
        if !listenerFailures.isMultiple(of: 2), let link, let address = IPv4Address(Data(link.ipv4)) {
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
        guard listener != nil, configuration.entrance.welcomes(connection.endpoint.ipv4, in: link?.subnets ?? []) else {
            return connection.cancel()
        }
        makeSession(with: connection, over: connection.endpoint.isLoopback ? .cable : .network)?.start()
    }

    private func makeSession(with client: NWConnection, over way: TabletWay) -> SocksSession? {
        guard sessions.count < Self.maximumSessions else {
            client.cancel()
            return nil
        }
        let session = SocksSession(client: client, way: way, egress: egress, traffic: traffic, queue: queue, delegate: self)
        sessions[ObjectIdentifier(session)] = session
        return session
    }

    private func endSessions(over ways: Set<TabletWay>) {
        sessions.values.filter { ways.contains($0.way) }.forEach { $0.end(broken: true) }
        if let lastLogin, ways.contains(lastLogin.way) { self.lastLogin = nil }
        lastAttempt = nil
    }

    private var isAirDropInUse: Bool { sessions.values.contains { $0.way == .airDrop } }
}

extension SocksServer: AirLinkDelegate {
    func airLinkDidChange() {
        publish(.now)
    }

    func airLink(handsOver connection: NWConnection, after first: Data, isComplete: Bool) {
        lastLogin = (.now, .airDrop)
        makeSession(with: connection, over: .airDrop)?.start(after: first, isComplete: isComplete)
    }

    func airLink(notes line: String) {
        onNote?(line)
    }
}

extension SocksServer: SocksSessionDelegate {
    func session(from peer: NWEndpoint, over way: TabletWay, tried code: [UInt8]) -> CodeGuard.Verdict {
        let verdict = codeGuard.judge(code, from: peer.ipv4 ?? [])
        switch verdict {
        case .right: lastLogin = (.now, way)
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
    /// 이중 스택 소켓은 IPv4 주소를 ::ffff:1.2.3.4 꼴로 보여 주기도 한다. ::1은 127.0.0.1로 친다.
    var ipv4: [UInt8]? {
        switch self {
        case .hostPort(.ipv4(let address), _): return Array(address.rawValue)
        case .hostPort(.ipv6(let address), _):
            return (address.isLoopback ? IPv4Address.loopback : address.asIPv4).map { Array($0.rawValue) }
        default: return nil
        }
    }

    var isLoopback: Bool {
        ipv4.map(Subnet.loopback.contains) ?? false
    }
}
