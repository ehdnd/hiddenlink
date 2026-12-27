/// 탭과 함께 쓰는 Wi-Fi에서 이 iPhone이 받은 주소.
struct WifiAddress: Equatable {
    var ipv4: [UInt8]
    var subnets: [Subnet]

    var text: String {
        ipv4.map { String($0) }.joined(separator: ".")
    }

    var isSelfAssigned: Bool {
        ipv4.starts(with: [169, 254])
    }

    /// Wi-Fi에 IPv4 주소가 없으면 nil. includingWired는 유선으로만 연결된 시험용 Mac을 위한 것이다.
    static func current(includingWired: Bool) -> WifiAddress? {
        let subnets = InterfaceAddress.all()
            .filter { $0.kind == .wifi || (includingWired && $0.kind == .wired) }
            .map(\.subnet)
        return subnets.first { $0.address.count == 4 }
            .map { WifiAddress(ipv4: $0.address, subnets: subnets) }
    }
}
