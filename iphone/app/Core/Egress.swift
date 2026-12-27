import Foundation
import Network

/// 인터넷 쪽 연결을 만든다. 셀룰러가 없다고 다른 길로 돌아가지 않는다.
final class Egress {
    /// 탭과 함께 쓰는 Wi-Fi 대역. 여기로는 내보내지 않는다.
    var localSubnets: [Subnet] = []
    /// UDP 소켓을 묶을 인터페이스의 번호. 셀룰러가 잠들었거나 IPv4 주소가 없으면 nil이고, 그때는 NWConnection이 알아서 한다.
    var interface: Int?
    /// 시스템이 셀룰러 길이 없다고 할 때 대신 쓸, 직접 찾은 셀룰러 인터페이스.
    var detour: NWInterface?

    private let cellularOnly: Bool

    init(cellularOnly: Bool) {
        self.cellularOnly = cellularOnly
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
        if let detour {
            parameters.requiredInterface = detour
        } else if cellularOnly {
            parameters.requiredInterfaceType = .cellular
        }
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

extension NWConnection {
    /// 잠들어 있던 셀룰러를 이 연결이 깨우는 중이다. 이때의 .waiting은 실패가 아니다.
    var isWakingCellular: Bool {
        currentPath?.status == .requiresConnection
    }
}
