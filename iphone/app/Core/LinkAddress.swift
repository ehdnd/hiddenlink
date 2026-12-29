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
    /// alias를 주면 그 인터페이스만 본다.
    static func current(through kinds: [InterfaceAddress.Kind], alias: String? = nil) -> LinkAddress? {
        let all = InterfaceAddress.all().filter { alias == nil || $0.name == alias }
        let subnets = kinds.flatMap { kind in
            // Wi-Fi만 볼 때가 아니면 스스로 정한 주소는 치지 않는다. 컴퓨터에 USB로 꽂기만 해도 그런 주소가 생긴다.
            all.filter { $0.kind == kind && (kinds == [.wifi] || !isSelfAssigned($0.subnet.address)) }.map(\.subnet)
        }
        let own = subnets.map(\.address).filter { $0.count == 4 }
        return (own.first { !isSelfAssigned($0) } ?? own.first).map { LinkAddress(ipv4: $0, subnets: subnets) }
    }

    private static func isSelfAssigned(_ ipv4: [UInt8]) -> Bool {
        ipv4.starts(with: [169, 254])
    }
}

extension Entrance {
    /// 탭이 들어올 수 있는 인터페이스의 종류.
    var kinds: [InterfaceAddress.Kind] {
        switch self {
        case .wifiAndCable: return [.wifi]
        case .tethering: return [.wifi, .wired, .other]
        case .anywhere: return [.wifi, .wired]
        }
    }
}
