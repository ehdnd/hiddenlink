import Foundation
import Network

/// 인터넷 쪽 연결을 만든다. 셀룰러가 없다고 다른 길로 돌아가지 않는다.
final class Egress {
    /// 탭과 함께 쓰는 Wi-Fi 대역. 여기로는 내보내지 않는다.
    var localSubnets: [Subnet] = []
    /// 셀룰러에 이 버전의 주소가 있는지. 없으면 시스템이 다른 버전으로 바꿔 보내므로 주소를 정해 두면 안 된다.
    var supportsIPv4 = true
    var supportsIPv6 = true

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

    /// 허용하지 않는 목적지면 nil. 포트를 주면 되도록 그 포트로 내보낸다.
    func udpConnection(to destination: Destination, from port: NWEndpoint.Port?) -> NWConnection? {
        let parameters = NWParameters(dtls: nil, udp: NWProtocolUDP.Options())
        if let port, let host = ownHost(for: destination.host) {
            parameters.allowLocalEndpointReuse = true
            parameters.requiredLocalEndpoint = .hostPort(host: host, port: port)
        }
        return connection(to: destination, using: parameters)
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
        guard destination.port != 0, !destination.host.isLocal(subnets: localSubnets),
              let port = NWEndpoint.Port(rawValue: destination.port),
              let host = endpointHost(destination.host)
        else { return nil }
        if cellularOnly { parameters.requiredInterfaceType = .cellular }
        parameters.preferNoProxies = true
        return NWConnection(host: host, port: port, using: parameters)
    }

    private func ownHost(for remote: Destination.Host) -> NWEndpoint.Host? {
        switch remote.normalized {
        case .ipv4 where supportsIPv4: return .ipv4(.any)
        case .ipv6 where supportsIPv6: return .ipv6(.any)
        default: return nil
        }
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
