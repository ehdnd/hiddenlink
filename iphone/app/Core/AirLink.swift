import CryptoKit
import Foundation
import Network
import Security

protocol AirLinkDelegate: AnyObject {
    func airLinkDidChange()
    /// 탭이 connection을 쓰기 시작했다. first는 탭이 보낸 첫 바이트다.
    func airLink(handsOver connection: NWConnection, after first: Data, isComplete: Bool)
    /// 시험 기록에 남길 일.
    func airLink(notes line: String)
}

/// 에어드롭이 쓰는 무선 통로로 짝을 지은 탭과 잇는다. 모든 함수와 콜백은 서버 큐에서만 돈다.
///
/// 이 통로에서는 탭의 앱이 먼저 접속할 수 없다. 그래서 이쪽에서 여분의 연결을 늘 열어 두고, 탭은 인터넷에 접속할 때마다 하나씩 쓴다.
/// 통로는 암호화되지 않고 누구나 들어올 수 있어서 TLS를 쓴다. 탭의 열쇠와 이쪽이 보낼 비밀값은 QR 코드에서 읽었다.
final class AirLink: @unchecked Sendable {
    weak var delegate: AirLinkDelegate?
    private(set) var state = ServerStatus.AirDrop.off
    /// 이어져 있다는 것을 확인한 횟수.
    var proofs: Int { plan.proofs }

    /// 탭이 자기를 알리는 이름과 이 앱이 자기를 알리는 이름. Info.plist의 NSBonjourServices에도 있어야 한다.
    private static let service = "_hiddenlink-tab._tcp"
    private static let ownService = "_hiddenlink._tcp"

    private let queue: DispatchQueue
    /// 탭의 열쇠를 살펴보는 곳. 그 안에서 시스템이 무엇을 기다리더라도 탭이 쓰고 있는 연결까지 멈추지는 않게 서버 큐와 나눈다.
    private let keyQueue = DispatchQueue(label: "app.hiddenlink.key", qos: .userInitiated)
    private var tablet: PairedTablet?
    private var listener: NWListener?
    private var lastAnnouncement = ContinuousClock.now
    /// 되지 않는다는 말을 듣기 전에는 이름을 알리고 있는 것으로 본다.
    private var isAnnouncing = false
    /// 이름을 알리는 일을 두고 마지막으로 적은 말.
    private var announcement: String?
    /// 이 iPhone의 에어드롭 무선이 켜져 있는지. 아직 보지 않았으면 nil.
    private var hasRadio: Bool?
    private var browser: NWBrowser?
    private var lastBrowse = ContinuousClock.now
    private var isDenied = false
    private var plan = DialPlan<NWEndpoint>(at: .now)
    private var connections: [Int: NWConnection] = [:]
    private var wakeUp: ContinuousClock.Instant?

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    func start(with tablet: PairedTablet) {
        self.tablet = tablet
        plan.restart(at: .now, withSameTablet: false)
        announce()
        browse()
        update()
    }

    func stop() {
        guard tablet != nil else { return }
        if let line = plan.takeLine(at: .now) { delegate?.airLink(notes: line) }
        tablet = nil
        listener?.cancel()
        listener = nil
        browser?.cancel()
        browser = nil
        (announcement, hasRadio) = (nil, nil)
        isDenied = false
        hangUp()
        state = .off
    }

    /// 앱이 멈춰 있는 동안 연결도 탭을 찾던 일도 죽었을 수 있다.
    func restart() {
        guard tablet != nil else { return }
        hangUp()
        plan.restart(at: .now, withSameTablet: true)
        announce()
        browse()
        update()
    }

    /// 사용자가 앱으로 돌아왔다. 설정에서 권한을 주고 왔을 수 있다.
    func lookAgain() {
        if tablet != nil { renew(after: .seconds(1), at: .now) }
    }

    /// 한 번 사라진 이름은 다시 나타나도 알려 주지 않을 때가 있고, 사용자가 권한을 주어도 스스로 깨어나지 않을 때가 있다.
    /// 그래서 이름이 필요한데 보이지 않으면 찾는 일을 새로 시작한다. 알리는 일도 되지 않고 있으면 그렇게 한다.
    private func renew(after age: Duration, at now: ContinuousClock.Instant) {
        if !isAnnouncing && now - lastAnnouncement >= age { announce() }
        if (browser == nil || plan.needsName) && now - lastBrowse >= age { browse() }
    }

    func tick(_ now: ContinuousClock.Instant, isInUse: Bool) {
        guard tablet != nil else { return }
        checkRadio()
        plan.tick(at: now, isInUse: isInUse)
        renew(after: .seconds(30), at: now)
        // 권한이 없어도 처음에는 잘 찾고 있는 것처럼 알려 온다. 조금 지나도 그대로여야 정말 그런 것이다.
        if isDenied && browser?.state == .ready && now - lastBrowse >= .seconds(2) { isDenied = false }
        if plan.tally.isDue(at: now), let line = plan.takeLine(at: now) { delegate?.airLink(notes: line) }
        update()
    }

    private func update() {
        guard let tablet else { return }
        let now = ContinuousClock.now
        let (dials, drops) = plan.next(at: now)
        drops.forEach { connections.removeValue(forKey: $0)?.abandon() }
        dials.forEach { dial($0.id, to: $0.place, of: tablet) }
        if let retry = plan.retry, retry > now, retry != wakeUp {
            wakeUp = retry
            queue.asyncAfter(deadline: .now() + (retry - now) / .seconds(1)) { [weak self] in self?.update() }
        }
        let new = isDenied && plan.state != .open ? .denied : plan.state
        guard new != state else { return }
        state = new
        delegate?.airLinkDidChange()
    }

    /// 이 무선은 쓰는 앱이 있을 때만 켜지고, 그동안에만 주소가 있다. 무엇이 통로를 여는지 시험 기록에서 알 수 있다.
    private func checkRadio() {
        let isOn = InterfaceAddress.all().contains { $0.name == "awdl0" }
        guard isOn != hasRadio else { return }
        hasRadio = isOn
        delegate?.airLink(notes: "이 iPhone의 에어드롭 무선: \(isOn ? "켜짐" : "꺼짐")")
    }

    private func hangUp() {
        connections.values.forEach { $0.abandon() }
        connections = [:]
    }

    // MARK: 찾기

    private static func nearby(_ parameters: NWParameters) -> NWParameters {
        parameters.includePeerToPeer = true
        parameters.prohibitedInterfaceTypes = [.cellular]
        return parameters
    }

    /// 탭이 물으면 이 앱이 통로에 있다고 시스템이 답하게 한다. 들어오는 연결은 받지 않는다.
    /// 실제 기기에서 이 통로가 되는 것은 이렇게 알리면서 확인했다. 없어도 되는지는 아직 모른다.
    private func announce() {
        listener?.cancel()
        listener = try? NWListener(using: Self.nearby(.tcp))
        lastAnnouncement = .now
        guard let listener else { return announcementDidFail("시작할 수 없음") }
        isAnnouncing = true
        listener.service = NWListener.Service(name: "HiddenLink", type: Self.ownService)
        listener.newConnectionHandler = { $0.cancel() }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, listener === self.listener else { return }
            switch state {
            case .waiting(let error), .failed(let error): self.announcementDidFail(error.reason)
            default: break
            }
        }
        listener.serviceRegistrationUpdateHandler = { [weak self, weak listener] change in
            guard let self, let listener, listener === self.listener, case .add = change else { return }
            self.isAnnouncing = true
            self.note(announcement: "이 앱의 이름을 알리기 시작함")
        }
        listener.start(queue: queue)
    }

    private func announcementDidFail(_ reason: String) {
        isAnnouncing = false
        note(announcement: "이 앱의 이름을 알리지 못함: \(reason)")
    }

    /// 다시 해 볼 때마다 같은 말을 적지는 않는다.
    private func note(announcement line: String) {
        guard line != announcement else { return }
        announcement = line
        delegate?.airLink(notes: line)
    }

    private func browse() {
        // 먼저 끝내야 한다. 같은 것을 찾는 일이 이미 있으면 시스템은 새로 찾지 않고 그 일에 얹기만 한다.
        self.browser?.cancel()
        let browser = NWBrowser(for: .bonjour(type: Self.service, domain: nil), using: Self.nearby(NWParameters()))
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, let browser, browser === self.browser else { return }
            self.browserDidChange(to: state)
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, let browser, browser === self.browser else { return }
            self.see(Set(results.map(\.endpoint)))
        }
        browser.start(queue: queue)
        self.browser = browser
        lastBrowse = .now
    }

    private func browserDidChange(to state: NWBrowser.State) {
        switch state {
        case .waiting(let error), .failed(let error):
            isDenied = error.isPolicy
            if !isDenied { delegate?.airLink(notes: "탭을 찾지 못함: \(error.reason)") }
            if case .failed = state {
                // 이 브라우저는 더 알려 주지 않는다. 다음 lookAgain이 새로 시작한다.
                browser?.cancel()
                browser = nil
                see([])
            }
        default:
            break
        }
        update()
    }

    private func see(_ names: Set<NWEndpoint>) {
        if !names.isEmpty { isDenied = false }
        let hadNames = !plan.names.isEmpty
        if plan.see(names) {
            delegate?.airLink(notes: "탭의 이름이 보임")
        } else if hadNames && plan.names.isEmpty {
            delegate?.airLink(notes: "탭의 이름이 사라짐")
        }
        update()
    }

    // MARK: 걸기

    private func dial(_ id: Int, to place: NWEndpoint, of tablet: PairedTablet) {
        let connection = NWConnection(to: place, using: parameters(for: id, of: tablet))
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in self?.connection(id, didChangeTo: state) }
        connection.viabilityUpdateHandler = { [weak self] isViable in
            self?.plan.calls[id]?.isViable = isViable
            self?.update()
        }
        connection.start(queue: queue)
    }

    private func parameters(for id: Int, of tablet: PairedTablet) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        tcp.connectionDropTime = 45  // 보낸 것에 답이 없을 때도 이만큼만 기다린다.
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        sec_protocol_options_set_verify_block(options, { [weak self, queue] handshake, _, complete in
            let isOurs = Self.pin(from: handshake) == tablet.pin
            // 이름으로 건 연결은 열쇠가 달라도 실패했다고 알려 주지 않는다.
            if !isOurs { queue.async { self?.end(id, .stranger) } }
            complete(isOurs)
        }, keyQueue)
        return Self.nearby(NWParameters(tls: tls, tcp: tcp))
    }

    /// 탭이 가진 것이 확인되는 열쇠는 첫 인증서의 것뿐이다. SecTrust에서 꺼내면 안 된다. 다른 프로세스(trustd)가 인증서를 살펴보고
    /// 답할 때까지 기다리는데, 그 답이 1분 넘게 오지 않을 때가 있다.
    private static func pin(from handshake: sec_protocol_metadata_t) -> Data? {
        var chain: [sec_certificate_t] = []
        sec_protocol_metadata_access_peer_certificate_chain(handshake) { chain.append($0) }
        guard let first = chain.first, let key = SecCertificateCopyKey(sec_certificate_copy_ref(first).takeRetainedValue()),
              let point = SecKeyCopyExternalRepresentation(key, nil) else { return nil }
        return Data(SHA256.hash(data: point as Data))
    }

    private func connection(_ id: Int, didChangeTo state: NWConnection.State) {
        guard let connection = connections[id], let tablet else { return }
        switch state {
        case .ready:
            connection.send(content: Data([1]) + tablet.secret, completion: .contentProcessed { _ in })
            plan.callIsReady(id, at: connection.remoteAddress, over: connection.currentPath?.availableInterfaces.first?.name, now: .now)
            awaitFirstByte(on: connection, id)
            update()
        case .waiting(let error) where !error.isFinal:
            plan.calls[id]?.trouble = error.reason
        case .waiting(let error), .failed(let error):
            end(id, .broken(error.reason))
        default:
            break
        }
    }

    private func awaitFirstByte(on connection: NWConnection, _ id: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: SocksSession.chunkSize) { [weak self] data, _, isComplete, error in
            guard let self, self.connections[id] != nil else { return }
            guard let data, !data.isEmpty else { return self.end(id, error.map { .broken($0.reason) } ?? .closed) }
            self.connections[id] = nil
            connection.viabilityUpdateHandler = nil
            self.plan.callWasUsed(id)
            self.delegate?.airLink(handsOver: connection, after: data, isComplete: isComplete)
            self.update()
        }
    }

    private func end(_ id: Int, _ ending: CallEnding) {
        guard let connection = connections.removeValue(forKey: id) else { return }
        connection.abandon()
        plan.callDidEnd(id, ending, now: .now)
        update()
    }
}

private extension NWConnection {
    /// 더는 듣지 않고 바로 닫는다.
    func abandon() {
        stateUpdateHandler = nil
        viabilityUpdateHandler = nil
        forceCancel()
    }

    /// 이어진 상대의 주소. 링크 로컬 주소는 인터페이스가 붙어 있어야 다시 걸 수 있다.
    var remoteAddress: NWEndpoint? {
        guard let path = currentPath, let remote = path.remoteEndpoint else { return nil }
        guard case .hostPort(.ipv6(let address), let port) = remote, address.isLinkLocal, address.interface == nil,
              let whole = IPv6Address(address.rawValue, path.availableInterfaces.first) else { return remote }
        return .hostPort(host: .ipv6(whole), port: port)
    }
}

private extension NWError {
    /// 설정에서 이 앱의 로컬 네트워크 사용을 껐다 (kDNSServiceErr_PolicyDenied).
    var isPolicy: Bool {
        if case .dns(-65570) = self { return true }
        return false
    }

    /// 기다려도 나아지지 않는다. 길이 없는 것은 통로가 깨어나면 풀릴 수 있다.
    var isFinal: Bool {
        switch self {
        case .posix(.ECONNREFUSED), .posix(.ECONNRESET), .tls: return true
        default: return false
        }
    }

    var reason: String {
        switch self {
        case .posix(.ECONNREFUSED): return "거절됨"
        case .posix(.ECONNRESET): return "탭이 끊음"
        case .posix(.ETIMEDOUT): return "답이 없음"
        case .posix(.ENETDOWN), .posix(.ENETUNREACH), .posix(.EHOSTUNREACH): return "길이 없음"
        case .posix(let code): return "오류 \(code.rawValue)"
        case .dns(let code): return "이름 오류 \(code)"
        case .tls(let code): return "암호화 오류 \(code)"
        default: return "\(self)"
        }
    }
}
