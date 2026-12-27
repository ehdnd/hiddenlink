import Darwin
import Network

/// 직접 찾아본 셀룰러 인터페이스. 길이 있어도 시스템이 막거나 통화용일 수 있어서, 답을 받아 보기 전에는 되는지 알 수 없다.
struct CellularInterface {
    let name: String
    let index: Int
    /// 인터넷으로 가는 길이 있는지.
    let hasIPv4: Bool
    let hasIPv6: Bool

    var hasRoute: Bool { hasIPv4 || hasIPv6 }

    /// NWInterface는 만들 수 없지만, 인터페이스를 적은 주소를 읽히면 얻을 수 있다.
    var nwInterface: NWInterface? {
        IPv6Address("fe80::1%\(name)")?.interface
    }

    /// 데이터용은 보통 맨 앞의 pdp_ip0이고, 뒤에는 통화용도 있다. alias는 셀룰러로 여길 시험용 인터페이스다.
    static func all(alias: String? = nil) -> [CellularInterface] {
        var seen: Set<String> = []
        return InterfaceAddress.all()
            .filter { ($0.kind == .cellular || $0.name == alias) && seen.insert($0.name).inserted }
            .map(\.name)
            .sorted()
            .compactMap(CellularInterface.init)
    }

    private init?(name: String) {
        let index = if_nametoindex(name)
        guard index != 0 else { return nil }
        self.name = name
        self.index = Int(index)
        hasIPv4 = Self.hasIPv4Route(through: index)
        hasIPv6 = Self.hasIPv6Route(through: index)
    }

    // UDP 소켓의 connect는 길만 찾아보고 아무것도 보내지 않는다.

    private static func hasIPv4Route(through index: UInt32) -> Bool {
        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = UInt16(53).bigEndian
        remote.sin_addr.s_addr = inet_addr("1.1.1.1")
        return canConnect(to: remote, family: AF_INET, level: IPPROTO_IP, option: IP_BOUND_IF, index: index)
    }

    private static func hasIPv6Route(through index: UInt32) -> Bool {
        var remote = sockaddr_in6()
        remote.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        remote.sin6_family = sa_family_t(AF_INET6)
        remote.sin6_port = UInt16(53).bigEndian
        inet_pton(AF_INET6, "2606:4700:4700::1111", &remote.sin6_addr)
        return canConnect(to: remote, family: AF_INET6, level: IPPROTO_IPV6, option: IPV6_BOUND_IF, index: index)
    }

    private static func canConnect<Address>(to remote: Address, family: Int32, level: Int32, option: Int32,
                                            index: UInt32) -> Bool {
        let descriptor = socket(family, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var index = index
        guard setsockopt(descriptor, level, option, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0 else { return false }
        return withUnsafePointer(to: remote) { remote in
            remote.withMemoryRebound(to: sockaddr.self, capacity: 1) { remote in
                connect(descriptor, remote, socklen_t(MemoryLayout<Address>.size)) == 0
            }
        }
    }
}
