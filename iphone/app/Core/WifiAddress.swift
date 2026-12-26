import Darwin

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
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        let control = socket(AF_INET, SOCK_DGRAM, 0)
        guard control >= 0 else { return nil }
        defer { close(control) }

        var ipv4: [UInt8]?
        var subnets: [Subnet] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = entry.pointee.ifa_addr, let mask = entry.pointee.ifa_netmask,
                  let layout = layout(ofFamily: Int32(address.pointee.sa_family)),
                  let kind = interfaceKind(String(cString: entry.pointee.ifa_name), control: control),
                  kind == .wifi || (includingWired && kind == .wired)
            else { continue }
            let subnet = Subnet(address: bytes(of: address, at: layout), mask: bytes(of: mask, at: layout))
            subnets.append(subnet)
            if ipv4 == nil, subnet.address.count == 4 { ipv4 = subnet.address }
        }
        return ipv4.map { WifiAddress(ipv4: $0, subnets: subnets) }
    }

    /// sockaddr_in과 sockaddr_in6에서 주소가 놓인 자리.
    private static func layout(ofFamily family: Int32) -> Range<Int>? {
        switch family {
        case AF_INET: return 4..<8
        case AF_INET6: return 8..<24
        default: return nil
        }
    }

    /// 커널은 넷마스크 끝의 0을 잘라서 주므로 sa_len 뒤는 0으로 본다.
    private static func bytes(of address: UnsafeMutablePointer<sockaddr>, at range: Range<Int>) -> [UInt8] {
        let raw = UnsafeRawBufferPointer(start: address, count: Int(address.pointee.sa_len))
        return range.map { $0 < raw.count ? raw[$0] : 0 }
    }

    private enum InterfaceKind {
        case wired, wifi
    }

    /// 이름보다 기능을 먼저 본다. TN3179가 권하는 방법이다.
    private static func interfaceKind(_ name: String, control: Int32) -> InterfaceKind? {
        // struct ifreq: 이름 16바이트, 이어지는 16바이트의 앞 4바이트로 종류가 돌아온다.
        var request = [UInt8](repeating: 0, count: 32)
        request.replaceSubrange(0..<name.utf8.count, with: name.utf8)
        // SIOCGIFFUNCTIONALTYPE = _IOWR('i', 173, struct ifreq). 계산식 매크로라 Swift에는 보이지 않는다.
        let kind = ioctl(control, 0xc020_69ad, &request) == 0 ? request[16] : 0
        switch kind {
        case 2: return .wired  // IFRTYPE_FUNCTIONAL_WIRED
        case 3: return .wifi   // IFRTYPE_FUNCTIONAL_WIFI_INFRA
        default: return name == "en0" ? .wifi : nil  // iPhone의 Wi-Fi는 언제나 en0이다.
        }
    }
}
