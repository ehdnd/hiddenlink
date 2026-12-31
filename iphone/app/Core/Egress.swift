import Foundation
import Network

/// 인터넷 쪽 연결을 만든다. 셀룰러가 없다고 다른 길로 돌아가지 않는다.
final class Egress {
    /// 탭과 함께 쓰는 Wi-Fi 대역. 여기로는 내보내지 않는다.
    var localSubnets: [Subnet] = []
    /// UDP 소켓을 묶을 인터페이스의 번호. 그런 소켓으로 답을 받아 보기 전에는 nil이고, 그때는 NWConnection이 알아서 한다.
    var interface: Int?
    /// 셀룰러가 살아 있는지. 연결 하나의 실패가 잠깐일지 가릴 때 본다.
    var isUp = false
    /// nil이면 어디로든 내보낸다. 시험할 때만 그렇게 한다.
    var way: CellularWay?

    init(cellularOnly: Bool) {
        way = cellularOnly ? .system : nil
    }

    /// 허용하지 않는 목적지면 nil.
    func tcpConnection(to destination: Destination) -> NWConnection? {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        options.enableKeepalive = true
        options.keepaliveIdle = 300
        options.keepaliveInterval = 30
        options.keepaliveCount = 4
        return connection(to: destination, using: NWParameters(tls: nil, tcp: options))
    }

    /// 허용하지 않는 목적지면 nil.
    func udpConnection(to destination: Destination) -> NWConnection? {
        connection(to: destination, using: NWParameters(dtls: nil, udp: NWProtocolUDP.Options()))
    }

    func udpSocket(queue: DispatchQueue) -> UdpSocket? {
        interface.flatMap { UdpSocket(interface: $0, queue: queue) }
    }

    func allows(_ destination: Destination) -> Bool {
        destination.port != 0 && !destination.host.isLocal(subnets: localSubnets)
    }

    /// 이 .waiting이 끝이 아니라 곧 이어질 수도 있는지.
    ///
    /// IPv6만 있는 셀룰러에서 IPv4 주소로 연결하면 iOS는 먼저 길이 없다고 했다가, 통신사의 NAT64 주소로 바꾸어 이어 준다.
    /// 거절처럼 상대가 준 답이면 기다릴 까닭이 없다.
    func mayRecover(_ connection: NWConnection, to destination: Destination, from error: NWError) -> Bool {
        if connection.isWakingCellular { return true }
        guard isUp, case .ipv4 = destination.host.normalized, case .posix(let code) = error else { return false }
        return [.ENETDOWN, .ENETUNREACH, .EHOSTUNREACH, .EADDRNOTAVAIL].contains(code)
    }

    static func reply(for error: NWError, on path: NWPath?) -> SocksReply {
        if path?.status == .unsatisfied { return .networkUnreachable }
        switch error {
        case .posix(let code): return SocksReply(code)
        case .dns: return .hostUnreachable
        default: return .generalFailure
        }
    }

    private func connection(to destination: Destination, using parameters: NWParameters) -> NWConnection? {
        guard allows(destination),
              let port = NWEndpoint.Port(rawValue: destination.port),
              let host = endpointHost(destination.host)
        else { return nil }
        way?.apply(to: parameters)
        parameters.preferNoProxies = true
        return NWConnection(host: host, port: port, using: parameters)
    }

    private func endpointHost(_ host: Destination.Host) -> NWEndpoint.Host? {
        switch host.normalized {
        case .ipv4(let bytes): return IPv4Address(Data(bytes)).map { .ipv4($0) }
        case .ipv6(let bytes): return IPv6Address(Data(bytes)).map { .ipv6($0) }
        case .name(let name): return .name(name, nil)
        }
    }
}

private extension NWConnection {
    /// 잠들어 있던 셀룰러를 이 연결이 깨우는 중이다. 이때의 .waiting은 실패가 아니다.
    var isWakingCellular: Bool {
        currentPath?.status == .requiresConnection
    }
}
