import Foundation
import Network

/// 탭의 ‘히든링크 실험’ 앱이 JSON으로 시키는 일.
private struct LabOrder: Decodable {
    /// burst: UDP를 한꺼번에 보낸다. dial: 연결을 더 건다. look: 인터페이스가 센 것을 알려 준다.
    var `do`: String
    var count: Int?
    /// SO_NET_SERVICE_TYPE
    var service: Int32?

    var id: UInt16?
    var size: Int?
    var port: UInt16?
    /// socket, connected, network 가운데 하나.
    var way: String?
    /// 모두에게 보낼 때 그 주소. 없으면 탭에게만 보낸다.
    var group: String?

    var tag: Int?
}

private struct LabLook: Encodable {
    var interfaces: [[String: LabNumber]]
    /// AirDrop으로 보낼 시험 파일을 고르는 창이 떠 있는가.
    var sharing: Bool
}

/// 탭의 ‘히든링크 실험’ 앱을 찾아 들어가서 시키는 대로 한다. 에어드롭의 통로에서는 탭이 먼저 말을 걸 수 없어 늘 이쪽이 건다.
final class LabNetwork: @unchecked Sendable {
    /// 탭이 자기를 알리는 이름. Info.plist의 NSBonjourServices에도 있어야 한다.
    private static let tabletService = "_hiddenlink-tab._tcp"
    /// 이 앱이 자기를 알리는 이름. 탭은 이것으로 아이폰이 가까이 있는지 안다.
    private static let service = "_hiddenlink._tcp"
    private static let retryDelay = 2.0
    private static let watched: Set<String> = ["awdl0", "llw0", "en0", "lo0"]

    private let queue = DispatchQueue(label: "app.hiddenlink.lab.network", qos: .userInitiated)
    /// 꾸러미를 쏟는 일은 오래 걸리므로 따로 한다.
    private let bursts = DispatchQueue(label: "app.hiddenlink.lab.bursts", qos: .userInitiated)
    private let log: @Sendable (String) -> Void
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var tablets: Set<NWEndpoint> = []
    private var sessions: [ObjectIdentifier: LabSession] = [:]
    private var isSharing = false

    init(log: @escaping @Sendable (String) -> Void) {
        self.log = log
    }

    func start() {
        queue.async { [self] in
            guard browser == nil else { return }
            listener = announce()
            let browser = NWBrowser(for: .bonjour(type: Self.tabletService, domain: nil), using: Self.nearby(NWParameters()))
            browser.stateUpdateHandler = { [log] in log("탭 찾기: \($0)") }
            browser.browseResultsChangedHandler = { [weak self] results, _ in self?.tabletsDidChange(to: Set(results.map(\.endpoint))) }
            browser.start(queue: queue)
            self.browser = browser
        }
    }

    func stop() {
        queue.async { [self] in
            listener?.cancel()
            browser?.cancel()
            (listener, browser, tablets) = (nil, nil, [])
            sessions.values.forEach { $0.end("시험을 끔") }
        }
    }

    func setSharing(_ isSharing: Bool) {
        queue.async { [self] in self.isSharing = isSharing }
    }

    private static func nearby(_ parameters: NWParameters) -> NWParameters {
        parameters.includePeerToPeer = true
        parameters.prohibitedInterfaceTypes = [.cellular]
        return parameters
    }

    /// 이름만 알린다. 들어오는 연결은 받지 않는다.
    private func announce() -> NWListener? {
        guard let listener = try? NWListener(using: Self.nearby(.tcp)) else {
            log("이름을 알리지 못함")
            return nil
        }
        listener.service = NWListener.Service(name: "HiddenLink", type: Self.service)
        listener.stateUpdateHandler = { [log] in log("이름 알리기: \($0)") }
        listener.newConnectionHandler = { $0.cancel() }
        listener.start(queue: queue)
        return listener
    }

    private func tabletsDidChange(to found: Set<NWEndpoint>) {
        let new = found.subtracting(tablets)
        if !tablets.subtracting(found).isEmpty { log("탭의 이름이 사라짐") }
        tablets = found
        new.forEach { enter($0) }
    }

    private func enter(_ tablet: NWEndpoint, tag: Int = 0, service: Int32 = 0) {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        let parameters = Self.nearby(NWParameters(tls: nil, tcp: options))
        parameters.serviceClass = Self.serviceClass(service)
        let connection = NWConnection(to: tablet, using: parameters)
        let session = LabSession(connection, tablet: tablet, tag: tag, queue: queue, log: log) { [weak self] in self?.obey($0, from: $1) }
        session.onEnd = { [weak self] in self?.sessionDidEnd($0) }
        sessions[ObjectIdentifier(session)] = session
        session.start()
    }

    private func sessionDidEnd(_ session: LabSession) {
        sessions[ObjectIdentifier(session)] = nil
        guard session.tag == 0 else { return }
        queue.asyncAfter(deadline: .now() + Self.retryDelay) { [weak self] in
            guard let self, self.tablets.contains(session.tablet),
                  !self.sessions.values.contains(where: { $0.tablet == session.tablet && $0.tag == 0 }) else { return }
            self.enter(session.tablet)
        }
    }

    private static func serviceClass(_ service: Int32) -> NWParameters.ServiceClass {
        switch service {
        case NET_SERVICE_TYPE_BK: return .background
        case NET_SERVICE_TYPE_SIG: return .signaling
        case NET_SERVICE_TYPE_VI, NET_SERVICE_TYPE_RV, NET_SERVICE_TYPE_AV: return .interactiveVideo  // 전파에서는 셋이 같은 급이다.
        case NET_SERVICE_TYPE_VO: return .interactiveVoice
        case NET_SERVICE_TYPE_RD: return .responsiveData
        default: return .bestEffort
        }
    }

    // MARK: 시킨 일

    private func obey(_ json: Data, from session: LabSession) {
        guard let order = try? JSONDecoder().decode(LabOrder.self, from: json) else { return session.end("모르는 일을 시킴") }
        switch order.do {
        case "burst":
            burst(order, for: session)
        case "dial":
            let count = min(order.count ?? 1, 8)
            for _ in 0..<count { enter(session.tablet, tag: order.tag ?? 1, service: order.service ?? 0) }
            session.reply(["dialing": count])
        case "look":
            session.reply(LabLook(interfaces: Self.counters(), sharing: isSharing))
        default:
            session.end("모르는 일을 시킴: \(order.do)")
        }
    }

    private func burst(_ order: LabOrder, for session: LabSession) {
        let burst = LabBurst(id: order.id ?? 0, count: order.count ?? 0, size: order.size ?? 0, service: order.service ?? 0,
                             isConnected: order.way == "connected")
        guard var place = session.remote, let port = order.port else {
            return session.reply(LabBurst.Result(error: "탭의 주소를 모름"))
        }
        if let group = order.group {
            guard let address = IPv6Address("\(group)%\(place.interface.name)") else {
                return session.reply(LabBurst.Result(error: "모르는 주소"))
            }
            place.host = .ipv6(address)
        }
        let finish: @Sendable (LabBurst.Result) -> Void = { [queue, log] result in
            if let error = result.error { log("보내기 \(order.group ?? "탭에게만") \(order.way ?? ""): \(result.sent)개 뒤에 \(error)") }
            queue.async { session.reply(result) }
        }
        if order.way == "network" {
            let parameters = Self.nearby(.udp)
            parameters.serviceClass = Self.serviceClass(burst.service)
            let connection = NWConnection(host: place.host, port: NWEndpoint.Port(rawValue: port) ?? .any, using: parameters)
            return LabConnectionBurst(burst, connection, finish: finish).start(on: queue)
        }
        guard let address = place.bytes else { return session.reply(LabBurst.Result(error: "모르는 주소")) }
        let interface = UInt32(place.interface.index)
        bursts.async { finish(burst.send(to: LabBurst.place(address, port: port, scope: interface), through: interface)) }
    }

    /// 무선 통로가 지금까지 센 것. 보내기에 실패한 수도 여기에 있다.
    private static func counters() -> [[String: LabNumber]] {
        interfaces().map { name, data in
            ["name": .text(name), "mtu": .number(data.ifi_mtu), "rate": .number(data.ifi_baudrate),
             "보냄": .number(data.ifi_opackets), "보내기 실패": .number(data.ifi_oerrors),
             "모두에게 보냄": .number(data.ifi_omcasts), "보낸 바이트": .number(data.ifi_obytes),
             "받음": .number(data.ifi_ipackets), "받기 실패": .number(data.ifi_ierrors),
             "받다가 버림": .number(data.ifi_iqdrops), "부딪힘": .number(data.ifi_collisions)]
        }
    }

    struct Sent {
        var bytes: UInt32
        var failures: UInt32
    }

    /// 무선 통로마다 지금까지 내보낸 양.
    static func sent() -> [String: Sent] {
        let all = interfaces().filter { $0.name != "lo0" }.map { ($0.name, Sent(bytes: $0.data.ifi_obytes, failures: $0.data.ifi_oerrors)) }
        return Dictionary(all, uniquingKeysWith: { first, _ in first })
    }

    private static func interfaces() -> [(name: String, data: if_data)] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        return sequence(first: first, next: { $0.pointee.ifa_next }).compactMap { entry in
            let name = String(cString: entry.pointee.ifa_name)
            guard watched.contains(name), entry.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
                  let data = entry.pointee.ifa_data?.assumingMemoryBound(to: if_data.self).pointee else { return nil }
            return (name: name, data: data)
        }
    }
}

private enum LabNumber: Encodable {
    case text(String)
    case number(UInt32)

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let text): try container.encode(text)
        case .number(let number): try container.encode(number)
        }
    }
}

/// 소켓이 아니라 Network 프레임워크로 쏟는다. 두 길을 막는 규칙이 서로 다를 수 있다.
private final class LabConnectionBurst: @unchecked Sendable {
    private static let patience = 10.0

    private let burst: LabBurst
    private let connection: NWConnection
    private var finish: ((LabBurst.Result) -> Void)?
    private let start = DispatchTime.now().uptimeNanoseconds
    private var sent = 0

    init(_ burst: LabBurst, _ connection: NWConnection, finish: @escaping (LabBurst.Result) -> Void) {
        self.burst = burst
        self.connection = connection
        self.finish = finish
    }

    func start(on queue: DispatchQueue) {
        connection.stateUpdateHandler = { [self] state in
            switch state {
            case .ready: next()
            case .waiting(let error), .failed(let error): end("\(error)")
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.patience) { [self] in end("\(Int(Self.patience))초 안에 다 보내지 못함") }
    }

    private func next() {
        guard finish != nil else { return }
        guard sent < burst.count else { return end(nil) }
        connection.send(content: burst.datagram(sent), completion: .contentProcessed { [self] error in
            if let error { return end("\(error)") }
            sent += 1
            next()
        })
    }

    private func end(_ error: String?) {
        guard let finish else { return }
        self.finish = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        finish(LabBurst.Result(sent: sent, ms: Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000), error: error))
    }
}

/// 탭으로 건 연결 하나.
private final class LabSession: @unchecked Sendable {
    /// 이만큼 지나도 이어지지 않으면 그만두고 다시 건다.
    private static let patience = 6.0

    let tablet: NWEndpoint
    /// 스스로 건 것은 0, 탭이 더 걸라고 한 것은 탭이 준 번호.
    let tag: Int
    var onEnd: ((LabSession) -> Void)?

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let log: (String) -> Void
    private let onOrder: (Data, LabSession) -> Void
    private var responder = LabResponder()
    private var isSending = false
    private var isOver = false

    init(_ connection: NWConnection, tablet: NWEndpoint, tag: Int, queue: DispatchQueue, log: @escaping (String) -> Void,
         onOrder: @escaping (Data, LabSession) -> Void) {
        self.connection = connection
        self.tablet = tablet
        self.tag = tag
        self.queue = queue
        self.log = log
        self.onOrder = onOrder
    }

    struct Place {
        var host: NWEndpoint.Host
        var interface: NWInterface

        /// IPv6 주소의 바이트. IPv4 주소는 IPv6 꼴로 바꾼다.
        var bytes: [UInt8]? {
            switch host {
            case .ipv6(let address): return [UInt8](address.rawValue)
            case .ipv4(let address): return [UInt8](repeating: 0, count: 10) + [0xff, 0xff] + [UInt8](address.rawValue)
            default: return nil
            }
        }
    }

    /// 탭의 주소와 탭과 이어진 인터페이스.
    var remote: Place? {
        guard let path = connection.currentPath, case .hostPort(let host, _)? = path.remoteEndpoint else { return nil }
        var interface = path.availableInterfaces.first
        if case .ipv6(let address) = host { interface = address.interface ?? interface }
        return interface.map { Place(host: host, interface: $0) }
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.greet()
            case .waiting(let error): self.log("탭에 거는 중: \(error)")
            case .failed(let error): self.end("끊김, \(error)")
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.patience) { [weak self] in
            guard let self, self.connection.state != .ready else { return }
            self.end("탭이 받지 않음")
        }
    }

    private func greet() {
        if tag == 0 { log("탭으로 들어감: \(remote?.interface.name ?? "모르는 곳")") }
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm:ss"
        let version = ProcessInfo.processInfo.operatingSystemVersion
        reply(["tag": "\(tag)", "app": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
               "os": "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)", "clock": clock.string(from: Date()),
               "wifi": Self.isOnWiFi() ? "이어짐" : "이어지지 않음"])
        read()
    }

    /// Wi-Fi에 이어져 있으면 그 채널에도 들러야 해서 통로에 쓸 시간이 줄어든다.
    private static func isOnWiFi() -> Bool {
        InterfaceAddress.all().contains { $0.name == "en0" && $0.subnet.address.count == 4 }
    }

    func end(_ reason: String) {
        guard !isOver else { return }
        isOver = true
        connection.cancel()
        if tag == 0 { log("탭과 끊김: \(reason), 받음 \(responder.received), 보냄 \(responder.sent)") }
        onEnd?(self)
        onEnd = nil
    }

    func reply(_ answer: some Encodable) {
        guard let json = try? JSONEncoder().encode(answer) else { return end("답을 만들지 못함") }
        responder.reply(json)
        write()
    }

    private func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.isOver else { return }
            if let data { self.responder.feed(data) }
            if self.responder.isBroken { return self.end("모르는 명령이 옴") }
            let orders = self.responder.orders
            self.responder.orders = []
            orders.forEach { self.onOrder($0, self) }
            self.write()
            if isComplete || error != nil { return self.end("탭이 닫음") }
            self.read()
        }
    }

    private func write() {
        guard !isOver, !isSending, let next = responder.next(atMost: 64 * 1024) else { return }
        isSending = true
        connection.send(content: next, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.isSending = false
            self.write()
        })
    }
}
