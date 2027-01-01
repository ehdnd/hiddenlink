import Foundation
import Network

/// 탭이 Wi-Fi 같은 가까운 길로 들어와 셀룰러로 나가게 해 주는 SOCKS5 서버.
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
    /// 정말 답을 받은 방법.
    private var proven: CellularCheck.Finding?
    private var isOnline: Bool { proven?.servesTablet == true }
    private var failedTrials = 0
    private var isTrying = false
    /// 셀룰러가 정말 바뀔 때마다 커진다. 그전에 시작한 시험의 결과는 버린다.
    private var networkNumber = 0
    /// 지금 나가는 인터페이스의 이름. 시스템이 고른 길도 실제로는 이런 인터페이스 하나다.
    private var outgoing: String?
    /// 다음에 시험할 때. nil이면 바로 한다.
    private var nextTrial: ContinuousClock.Instant?
    /// 쓰던 방법이 안 되어 다시 고른 뒤로 이때까지는 더 나은 방법이 있어도 돌아가지 않는다. 되다 말다 하는 것일 수 있다.
    private var stayUntil: ContinuousClock.Instant?
    /// 직접 연 UDP 소켓으로 답을 받은 인터페이스.
    private var provenUdpInterface: Int?
    private var failedUdpTrials = 0
    private var nextUdpTrial: ContinuousClock.Instant?
    private var udpTrial: UdpTrial?
    private var link: LinkAddress?
    private var linkWatch = LinkWatch()

    private var listener: NWListener?
    private var listenerState = ServerStatus.Listener.stopped
    private var listenerFailures = 0

    private var sessions: [ObjectIdentifier: SocksSession] = [:]
    private var codeGuard: CodeGuard
    /// 마지막으로 맞는 코드를 낸 접속. address는 SocksSession의 것과 같다.
    private var lastLogin: (time: ContinuousClock.Instant, address: [UInt8]?)?
    /// 코드가 맞지 않은 탭의 마지막 모습.
    private var lastAttempt: (tablet: ServerStatus.Tablet, time: ContinuousClock.Instant, address: [UInt8]?)?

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
            link = nil
            linkWatch = LinkWatch()
            cellular = .unavailable
            cellularPath = nil
            proven = nil
            outgoing = nil
            forgetTrials()
            publish(.now)
        }
    }

    /// 옛 코드로 들어온 연결은 모두 끊는다. 와 있던 탭은 몇 초 뒤에야 다시 오지만, 새 코드를 모르는 것은 벌써 분명하다.
    func changeCode(to code: String) {
        queue.async { [self] in
            codeGuard = CodeGuard(code: code)
            endSessions()
            if published.tablet != .absent { lastAttempt = (.withoutCode, .now, published.isOnCable ? nil : link?.ipv4) }
            publish(.now)
        }
    }

    /// 이제 받지 않는 길로 이어진 탭은 바로 끊는다. 마침 주소가 사라져 있던 탭도 끊기지만, 나머지는 그대로 둔다.
    func changeEntrance(to entrance: Entrance) {
        queue.async { [self] in
            guard configuration.entrance != entrance else { return }
            configuration.entrance = entrance
            linkDidChange()
            endAbsentSessions()
        }
    }

    private func tick() {
        let now = ContinuousClock.now
        // 1초마다 와야 할 차례가 크게 늦었다면 앱이 멈춰 있었던 것이다. 그사이 수신 소켓은 죽었을 수 있다.
        if now - lastTick > .seconds(5) { closeListener(as: .opening) }
        lastTick = now
        checkLink()
        checkCellular()
        openListener()
        sessions.values.forEach { $0.tick(now) }
        traffic.measureSpeed(at: now)
        publish(now)
    }

    private func publish(_ now: ContinuousClock.Instant) {
        func isRecent(_ instant: ContinuousClock.Instant) -> Bool { now - instant < .seconds(30) }
        var status = ServerStatus()
        status.listener = listenerState
        status.port = listener?.port?.rawValue ?? configuration.port
        status.linkAddress = link?.text
        status.isSelfAssigned = link?.isSelfAssigned ?? false
        status.entrance = configuration.entrance
        status.addresses = Set(link?.subnets.map(\.address) ?? [])
        status.cellular = cellular
        status.hasVpn = hasVpn
        // 탭이 들어와 있는 주소. 케이블이면 nil이다.
        var arrivals = sessions.values.filter {
            $0.isRelaying && linkWatch.hasTablet(at: $0.address, lastHeard: $0.lastHeard, lastActivity: $0.lastActivity, now: now)
        }.map(\.address)
        status.connections = arrivals.count
        if let lastLogin, isRecent(lastLogin.time), linkWatch.isHere(lastLogin.address) { arrivals.append(lastLogin.address) }
        if !arrivals.isEmpty {
            status.tablet = .connected
            status.arrivals = Set(arrivals.compactMap { $0 })
            status.isOnCable = status.arrivals.isEmpty
        } else if let lastAttempt, isRecent(lastAttempt.time), linkWatch.isHere(lastAttempt.address) {
            status.tablet = lastAttempt.tablet
            status.isOnCable = lastAttempt.address == nil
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
        let isOffered = path.status != .unsatisfied || configuration.isAliasOffered
        guard configuration.cellularOnly else {
            // 시뮬레이터는 IPv4가 되는데도 둘 다 없다고 한다.
            let hasIPv4 = path.supportsIPv4 || !path.supportsIPv6
            use(nil, or: nil, through: nil,
                udpInterface: path.status == .satisfied && hasIPv4 ? path.availableInterfaces.first?.index : nil)
            egress.isUp = isOffered
            cellular = isOffered ? .available : .unavailable
            return
        }
        guard isOffered || path.unsatisfiedReason != .cellularDenied else {
            proven = nil
            use(.system, or: nil, through: nil, udpInterface: nil)
            egress.isUp = false
            cellular = .denied
            return
        }

        let found = CellularInterface.all(alias: configuration.cellularAlias).filter(\.hasRoute)
        let offered = configuration.isAliasOffered ? found.compactMap(\.nwInterface)
            : isOffered ? path.availableInterfaces.filter { $0.type == .cellular } : []
        var ways: [CellularWay] = offered.prefix(1).map { .offered($0) }
        if isOffered { ways.append(.system) }
        ways += found.filter { $0.name != offered.first?.name }.compactMap { $0.nwInterface.map { .found($0) } }
        // 잠든 셀룰러는 인터페이스가 없다고 나올 수도 있다. 그때마다 다시 시험하면 셀룰러가 쉬지 못한다.
        if let way = proven?.way, !ways.contains(way), path.status != .requiresConnection {
            proven = nil
            nextTrial = nil
        }

        let way = proven?.way ?? ways.first ?? .system
        let interface = way.interface ?? offered.first
        var name = interface?.name
        if case .found = way {
            cellular = isOnline ? .detour : proven == nil ? .unavailable : .silent
        } else {
            cellular = !isOffered ? .unavailable : !isOnline && failedTrials > 0 ? .silent : .available
            // 시스템이 권하는 차례만 달라졌으면 바뀌었다고 하지 않는다.
            if offered.contains(where: { $0.name == outgoing }) { name = outgoing }
        }
        let udpInterface = found.first { $0.index == interface?.index && $0.hasIPv4 }?.index
        // 인터페이스에 묶은 연결이 잠든 셀룰러를 깨우지 못하면 시스템이 깨우고, 시스템이 헤매면 묶은 연결이 낫다.
        use(way, or: isOffered ? ways.first { $0 != way } : nil, through: name,
            udpInterface: udpInterface == provenUdpInterface ? udpInterface : nil)
        egress.isUp = isOffered || proven != nil
        tryWays(ways)
        if let udpInterface { tryUdp(through: udpInterface) }
    }

    private func forgetTrials() {
        egress.cellularDidChange()
        networkNumber += 1
        isTrying = false
        // 답하지 않던 셀룰러는 답을 받아 볼 때까지 계속 그렇다고 한다.
        failedTrials = cellular == .silent ? 1 : 0
        nextTrial = nil
        stayUntil = nil
        udpTrial?.cancel()
        udpTrial = nil
        failedUdpTrials = 0
        nextUdpTrial = nil
        provenUdpInterface = nil
    }

    /// 나가는 인터페이스가 바뀌면 옛 인터페이스에 묶인 연결은 끊는다. 탭이 바로 다시 연결한다.
    /// 같은 인터페이스를 시스템이 고르느냐 직접 고르느냐만 바뀌었으면 그대로 둔다.
    private func use(_ way: CellularWay?, or secondWay: CellularWay?, through name: String?, udpInterface: Int?) {
        egress.way = way
        egress.secondWay = secondWay
        egress.interface = udpInterface
        guard let name, name != outgoing else { return }
        if outgoing != nil { sessions.values.forEach { $0.end(broken: true) } }
        outgoing = name
    }

    /// 통하는 방법이 있으면 탭이 쓰는 동안 1분마다 다시 보고, 없으면 바로 모두 해 본다.
    /// 탭이 없을 때는 다시 보지 않는다. 시험이 셀룰러를 깨우면 배터리가 닳는다. 다만 이름으로만 통하면 iOS가 통신사의 대역을
    /// 곧 알아낼 수도 있어서 몇 번 더 본다.
    private func tryWays(_ ways: [CellularWay]) {
        let now = ContinuousClock.now
        let wasOnline = isOnline, isStuck = egress.needsTrial && wasOnline
        guard !isTrying, !ways.isEmpty, isStuck || nextTrial.map({ now >= $0 }) ?? true else { return }
        if proven != nil && (wasOnline || failedTrials > 10) && published.tablet != .connected { return }
        isTrying = true
        egress.needsTrial = false
        // 앞에 있는 방법일수록 낫다. 제대로 통하는 것이 있으면 그보다 못한 것은 해 보지 않는다.
        var candidates = ways
        if wasOnline, !isStuck, let way = proven?.way, let last = ways.firstIndex(of: way) {
            let isStaying = stayUntil.map { now < $0 } ?? false
            candidates = isStaying ? [way] : Array(ways[...last])
        }
        let number = networkNumber
        CellularCheck.firstWorking(of: candidates, nat64: egress.nat64, on: queue) { [weak self] finding in
            guard let self, number == self.networkNumber else { return }
            self.isTrying = false
            let isOnline = finding?.servesTablet == true
            self.failedTrials = isOnline ? 0 : self.failedTrials + 1
            self.nextTrial = .now + .seconds(isOnline ? 60 : self.failedTrials > 10 ? 30 : 5)
            if isOnline || !wasOnline {
                // 쓰던 것도 되는데 더 나은 것을 찾았으면 이어져 있는 연결은 그대로 둔다.
                if wasOnline, let name = finding?.way.interface?.name { self.outgoing = name }
                self.proven = finding
                finding.map(self.egress.follow)
            } else if self.failedTrials > 1 {
                // 큰 파일을 올리는 동안에는 답이 늦을 수 있어서 한 번은 봐준다.
                self.proven = nil
                self.nextTrial = nil
                self.stayUntil = .now + .seconds(600)
            }
            self.checkCellular()
            self.publish(.now)
        }
    }

    /// 셀룰러에 IPv4 주소가 있어도 통신사가 IPv6만 쓰면 UDP 소켓이 통하지 않을 수 있다. 네트워크가 바뀔 때마다 답을 받아 본다.
    /// 잠깐 신호가 약했던 것일 수도 있어서, 답이 없으면 점점 드물게 다시 한다.
    private func tryUdp(through interface: Int) {
        guard udpTrial == nil, provenUdpInterface != interface, proven != nil, published.tablet == .connected,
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

    /// 수신은 주소에 묶지 않았으므로 닫지 않는다. 닫았다 열면 몇 초까지 접속이 거절될 수 있다.
    private func checkLink() {
        link = LinkAddress.current(through: configuration.entrance.kinds, alias: configuration.linkAlias)
        let subnets = link?.subnets ?? []
        if configuration.entrance != .anywhere { egress.localSubnets = subnets }
        linkWatch.see(subnets.map(\.address), at: .now)
        sessions.values.filter { !linkWatch.keeps($0.address) }.forEach { $0.end(broken: true) }
    }

    // MARK: 수신

    private func openListener() {
        guard listener == nil else { return }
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

        // 주소에도 네트워크의 종류에도 묶지 않는다. 그래야 네트워크가 하나도 없어도 케이블로 받고, 주소가 바뀌어도 그대로 쓴다.
        // 게다가 시스템은 개인용 핫스팟을 나눠 주는 쪽을 길로 치지 않는다. 누구를 받을지는 accept에서 가린다.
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
        guard listener != nil else { return connection.cancel() }
        checkLink()  // 마지막으로 본 뒤에 주소가 바뀌었을 수 있다. 앱이 멈춰 있었으면 더 그렇다.
        let peer = connection.endpoint.ipv4, subnets = link?.subnets ?? []
        guard configuration.entrance.welcomes(peer, in: subnets) else { return connection.cancel() }
        // 자리가 없으면, 주소가 사라져 돌아오기를 기다리는 연결보다 지금 온 연결이 먼저다.
        if sessions.count >= Self.maximumSessions { endAbsentSessions() }
        guard sessions.count < Self.maximumSessions else { return connection.cancel() }
        let session = SocksSession(client: connection, address: peer.flatMap(subnets.ownAddress),
                                   egress: egress, traffic: traffic, queue: queue, delegate: self)
        sessions[ObjectIdentifier(session)] = session
        session.start()
    }

    /// 지금 없는 주소로 들어온 연결을 끝낸다.
    private func endAbsentSessions() {
        sessions.values.filter { !linkWatch.isHere($0.address) }.forEach { $0.end(broken: true) }
    }

    private func endSessions() {
        sessions.values.forEach { $0.end(broken: true) }
        lastLogin = nil
        lastAttempt = nil
    }
}

extension SocksServer: SocksSessionDelegate {
    func session(from peer: NWEndpoint, to address: [UInt8]?, tried code: [UInt8]) -> CodeGuard.Verdict {
        let verdict = codeGuard.judge(code, from: peer.ipv4 ?? [])
        switch verdict {
        case .right: lastLogin = (.now, address)
        case .wrong: lastAttempt = (.wrongCode, .now, address)
        case .refused: lastAttempt = (.tooManyWrongCodes, .now, address)
        }
        return verdict
    }

    func sessionDidEnd(_ session: SocksSession) {
        sessions[ObjectIdentifier(session)] = nil
        guard session.isWaitingForCode else { return }
        // 코드를 새로 만들어야 한다는 안내는 코드 없이 다녀가는 탭 때문에 지우지 않는다.
        if let lastAttempt, lastAttempt.tablet == .tooManyWrongCodes, .now - lastAttempt.time < .seconds(30) { return }
        lastAttempt = (.withoutCode, .now, session.address)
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
}
