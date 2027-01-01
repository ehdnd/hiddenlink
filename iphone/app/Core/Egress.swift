import Foundation
import Network

/// 인터넷 쪽 연결을 만든다. 셀룰러가 없다고 다른 길로 돌아가지 않는다.
final class Egress {
    /// 목적지로 가는 길 하나.
    struct Route {
        fileprivate let way: CellularWay?
        fileprivate let host: NWEndpoint.Host
        fileprivate let port: NWEndpoint.Port
        /// IPv4 주소를 통신사의 대역으로 직접 바꾼 것인지.
        let isTranslated: Bool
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
    /// 통신사의 주소 변환 대역. 배우기 전에는 흔한 것으로 짐작한다.
    var nat64 = Nat64.wellKnown
    /// 마지막으로 이어진 IPv4 연결이 직접 바꾼 주소로 이어졌는지. 그렇다면 iOS는 아직 대역을 알아내지 못하고 있다.
    private(set) var isTranslating = false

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
        var translated: NWEndpoint.Host?
        switch destination.host.normalized {
        case .ipv4(let bytes):
            host = IPv4Address(Data(bytes)).map { .ipv4($0) }
            if way != nil { translated = IPv6Address(Data(nat64.translate(bytes))).map { .ipv6($0) } }
        case .ipv6(let bytes):
            host = IPv6Address(Data(bytes)).map { .ipv6($0) }
        case .name(let name):
            host = .name(name, nil)
        }
        guard let host else { return [] }
        var routes = [Route(way: way, host: host, port: port, isTranslated: false)]
        if let translated {
            routes.insert(Route(way: way, host: translated, port: port, isTranslated: true), at: isTranslating ? 0 : 1)
        }
        if let secondWay { routes.append(Route(way: secondWay, host: host, port: port, isTranslated: false)) }
        return routes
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
        guard isUp, case .ipv4 = route.host, case .posix(let code) = error else { return false }
        return [.ENETDOWN, .ENETUNREACH, .EHOSTUNREACH, .EADDRNOTAVAIL].contains(code)
    }

    /// 어느 길로 이어졌는지 보고 다음 연결이 먼저 갈 길을 정한다.
    func didConnect(_ connection: NWConnection, by route: Route) {
        if route.isTranslated { isTranslating = true }
        guard case .ipv4 = route.host else { return }
        isTranslating = false
        nat64 = Nat64(learnedFrom: connection) ?? nat64
    }

    /// 셀룰러가 바뀌면 부른다. 대역은 통신사가 잘 바꾸지 않으므로 짐작으로 남겨 둔다.
    func cellularDidChange() {
        isTranslating = false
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
        route.way?.apply(to: parameters)
        parameters.preferNoProxies = true
        return NWConnection(host: route.host, port: route.port, using: parameters)
    }
}

extension Nat64 {
    /// iOS가 IPv4 주소를 바꾸어 이어 준 연결에서 대역을 배운다. 그런 연결이 아니면 nil.
    init?(learnedFrom connection: NWConnection) {
        guard case .hostPort(.ipv4(let address), _) = connection.endpoint,
              case .hostPort(.ipv6(let translated), _)? = connection.currentPath?.remoteEndpoint else { return nil }
        self.init(from: Array(translated.rawValue), for: Array(address.rawValue))
    }
}

private extension NWConnection {
    /// 잠들어 있던 셀룰러를 이 연결이 깨우는 중이다. 이때의 .waiting은 실패가 아니다.
    var isWakingCellular: Bool {
        currentPath?.status == .requiresConnection
    }
}
