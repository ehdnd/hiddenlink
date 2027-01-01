import Foundation
import Network

/// 인터넷 쪽 연결을 만든다. 셀룰러가 없다고 다른 길로 돌아가지 않는다.
final class Egress {
    /// 나가는 방법.
    struct Method: Equatable {
        /// nil이면 어디로든 나간다.
        var way: CellularWay?
        /// IPv4 주소를 앱이 직접 바꾸면 그 대역.
        var nat64: Nat64?
    }

    /// 목적지로 가는 길 하나.
    struct Route {
        let method: Method
        fileprivate let host: NWEndpoint.Host
        fileprivate let port: NWEndpoint.Port
    }

    /// 탭과 함께 쓰는 Wi-Fi 대역. 여기로는 내보내지 않는다.
    var localSubnets: [Subnet] = []
    /// UDP 소켓을 묶을 인터페이스의 번호. 그런 소켓으로 답을 받아 보기 전에는 nil이고, 그때는 NWConnection이 알아서 한다.
    var interface: Int?
    /// 셀룰러가 살아 있는지. 연결 하나의 실패가 잠깐일지 가릴 때 본다.
    var isUp = false
    /// nil이면 어디로든 내보낸다. 시험할 때만 그렇게 한다.
    var way: CellularWay?
    /// way로 곧 이어지지 않는 연결은 이것으로도 해 본다.
    var secondWay: CellularWay?
    /// 통신사의 주소 변환 대역. 배우기 전에는 표준 대역으로 짐작한다.
    private(set) var nat64 = Nat64.wellKnown
    /// IPv4 주소로 마지막으로 이어진 방법. 다음에는 이것부터 해 본다.
    private var lastWorking: Method?
    /// 길을 못 찾는 UDP 연결이 있어서 모두 다시 시험해 볼 때인지. TCP는 Dialer가 다른 길을 찾지만, UDP는 이어져도 답이 올지
    /// 알 수 없다.
    var needsTrial = false

    init(cellularOnly: Bool) {
        way = cellularOnly ? .system : nil
    }

    /// 해 볼 차례대로. 허용하지 않는 목적지면 비어 있다.
    ///
    /// IPv6만 있는 셀룰러에서 IPv4 주소로 연결하면 iOS가 통신사의 대역을 물어 주소를 바꾸어 준다. 그 답을 놓치면 묻는 간격을
    /// 16초까지 늘리고, 그런 것이 없다는 답을 한 번 받으면 1분쯤 그대로 믿는다. 그동안에는 직접 바꾼 주소로만 나갈 수 있다.
    func routes(to destination: Destination) -> [Route] {
        guard allows(destination), let port = NWEndpoint.Port(rawValue: destination.port) else { return [] }
        let host: NWEndpoint.Host?
        var methods = [Method(way: way)]
        var address: [UInt8] = []
        switch destination.host.normalized {
        case .ipv4(let bytes):
            host = IPv4Address(Data(bytes)).map { .ipv4($0) }
            address = bytes
            if way != nil { methods += nat64.guesses.map { Method(way: way, nat64: $0) } }
        case .ipv6(let bytes):
            host = IPv6Address(Data(bytes)).map { .ipv6($0) }
        case .name(let name):
            host = .name(name, nil)
        }
        guard let host else { return [] }
        if let secondWay { methods.append(Method(way: secondWay)) }
        if let lastWorking, let place = methods.firstIndex(of: lastWorking) { methods.swapAt(0, place) }
        return methods.map { Route(method: $0, host: $0.nat64?.host(for: address) ?? host, port: port) }
    }

    func tcpConnection(by route: Route) -> NWConnection {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        options.enableKeepalive = true
        options.keepaliveIdle = 300
        options.keepaliveInterval = 30
        options.keepaliveCount = 4
        return connection(by: route, using: NWParameters(tls: nil, tcp: options))
    }

    func udpConnection(by route: Route) -> NWConnection {
        connection(by: route, using: NWParameters(dtls: nil, udp: NWProtocolUDP.Options()))
    }

    func udpSocket(queue: DispatchQueue) -> UdpSocket? {
        interface.flatMap { UdpSocket(interface: $0, queue: queue) }
    }

    func allows(_ destination: Destination) -> Bool {
        destination.port != 0 && !destination.host.isLocal(subnets: localSubnets)
    }

    /// 이 .waiting이 끝이 아니라 곧 이어질 수도 있는지. iOS는 IPv4 주소로 가는 길이 없다고 했다가도 주소를 바꾸어 이어 준다.
    /// 거절처럼 상대가 준 답이면 기다릴 까닭이 없다.
    func mayRecover(_ connection: NWConnection, by route: Route, from error: NWError) -> Bool {
        if connection.isWakingCellular { return true }
        guard isUp, case .ipv4 = route.host else { return false }
        return error.meansNoWayOut || error == .posix(.EHOSTUNREACH)
    }

    func didConnect(_ connection: NWConnection, by route: Route) {
        if case .ipv4 = route.host {
            nat64 = Nat64(learnedFrom: connection) ?? nat64
        } else if let used = route.method.nat64 {
            nat64 = used
        } else {
            return
        }
        lastWorking = route.method
    }

    /// 이어지지 않았을 때 부른다. 상대가 준 답이면 true이고, 그러면 다른 방법으로는 해 볼 까닭이 없다.
    @discardableResult
    func didFail(by route: Route, with error: NWError) -> Bool {
        if error.meansNoWayOut {
            if lastWorking == route.method { lastWorking = nil }
            return false
        }
        guard route.method.nat64 != nil else { return true }
        // 통한 적이 없는 대역이면 잘못 짐작한 것일 수 있고, 통하던 대역도 그사이 바뀌었을 수 있다.
        return route.method == lastWorking && error != .posix(.EHOSTUNREACH)
    }

    /// 시험에서 답을 받은 방법을 따른다.
    func follow(_ finding: CellularCheck.Finding) {
        nat64 = finding.nat64 ?? nat64
        lastWorking = Method(way: finding.way, nat64: finding.reach == .translated ? nat64 : nil)
    }

    /// 셀룰러가 바뀌면 부른다. 대역은 통신사가 잘 바꾸지 않으므로 짐작으로 남겨 둔다.
    func cellularDidChange() {
        lastWorking = nil
    }

    static func reply(for error: NWError, on path: NWPath?) -> SocksReply {
        // iOS가 주소를 바꾸어 준 연결은, 상대까지 가서 거절당했어도 길이 없다고 되어 있다.
        if error == .posix(.ECONNREFUSED) { return .refused }
        if path?.status == .unsatisfied { return .networkUnreachable }
        switch error {
        case .posix(let code): return SocksReply(code)
        case .dns: return .hostUnreachable
        default: return .generalFailure
        }
    }

    private func connection(by route: Route, using parameters: NWParameters) -> NWConnection {
        route.method.way?.apply(to: parameters)
        parameters.preferNoProxies = true
        return NWConnection(host: route.host, port: route.port, using: parameters)
    }
}

extension Nat64 {
    func host(for address: [UInt8]) -> NWEndpoint.Host {
        .ipv6(IPv6Address(Data(translate(address)))!)
    }

    /// iOS가 IPv4 주소를 바꾸어 이어 준 연결에서 대역을 배운다. 그런 연결이 아니면 nil.
    init?(learnedFrom connection: NWConnection) {
        guard case .hostPort(.ipv4(let address), _) = connection.endpoint,
              case .hostPort(.ipv6(let translated), _)? = connection.currentPath?.remoteEndpoint else { return nil }
        self.init(from: Array(translated.rawValue), for: Array(address.rawValue))
    }
}

private extension NWError {
    /// 이 기기에서 나갈 길이 없다는 것인지. 상대에게 가 보지도 못했다.
    var meansNoWayOut: Bool {
        guard case .posix(let code) = self else { return false }
        return [.ENETDOWN, .ENETUNREACH, .EADDRNOTAVAIL].contains(code)
    }
}

extension NWConnection {
    /// 잠들어 있던 셀룰러를 이 연결이 깨우는 중이다. 이때의 .waiting은 실패가 아니다.
    var isWakingCellular: Bool {
        currentPath?.status == .requiresConnection
    }
}
