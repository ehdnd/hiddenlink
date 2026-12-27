/// 탭과 이어진 길에서 이 iPhone이 받은 주소. 보통은 탭이 만든 Wi-Fi이다.
struct LinkAddress: Equatable {
    var ipv4: [UInt8]
    var subnets: [Subnet]

    var text: String {
        ipv4.map { String($0) }.joined(separator: ".")
    }

    var isSelfAssigned: Bool {
        Self.isSelfAssigned(ipv4)
    }

    /// 이어진 길에 IPv4 주소가 없으면 nil. 여럿이면 앞에 적은 종류의 것을 고르되, DHCP로 받지 못한 주소는 마지막에 쓴다.
    static func current(through kinds: [InterfaceAddress.Kind]) -> LinkAddress? {
        let links = kinds.flatMap { kind in InterfaceAddress.all().filter { $0.kind == kind } }.map(\.subnet)
        let own = links.map(\.address).filter { $0.count == 4 }
        return (own.first { !isSelfAssigned($0) } ?? own.first).map { LinkAddress(ipv4: $0, subnets: links) }
    }

    private static func isSelfAssigned(_ ipv4: [UInt8]) -> Bool {
        ipv4.starts(with: [169, 254])
    }
}

extension Entrance {
    /// 탭이 들어올 수 있는 인터페이스의 종류.
    var kinds: [InterfaceAddress.Kind] {
        switch self {
        case .wifi: return [.wifi]
        case .wifiAndTethering: return [.wifi, .hotspot, .wired]
        case .anywhere: return [.wifi, .wired]
        }
    }
}
