import Darwin

/// 이 기기의 네트워크 인터페이스에 붙은 주소 하나.
struct InterfaceAddress {
    enum Kind {
        case wired, wifi, cellular, vpn
        /// 그 밖의 것. 이 기기가 개인용 핫스팟을 나눠 주는 쪽(bridge100)이 여기에 든다.
        case other
    }

    var name: String
    /// 다른 기기와 이어지는 것이 아니면 nil.
    var kind: Kind?
    var subnet: Subnet

    static func all() -> [InterfaceAddress] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        let control = socket(AF_INET, SOCK_DGRAM, 0)
        guard control >= 0 else { return [] }
        defer { close(control) }

        return sequence(first: first, next: { $0.pointee.ifa_next }).compactMap { entry in
            guard let address = entry.pointee.ifa_addr,
                  let layout = layout(ofFamily: Int32(address.pointee.sa_family))
            else { return nil }
            let name = String(cString: entry.pointee.ifa_name)
            let mask = entry.pointee.ifa_netmask.map { bytes(of: $0, at: layout) }
            return InterfaceAddress(name: name, kind: kind(of: name, control: control),
                                    subnet: Subnet(address: bytes(of: address, at: layout),
                                                   mask: mask ?? layout.map { _ in 0xff }))
        }
    }

    /// 켜져 있는 VPN의 인터페이스. iOS가 스스로 만드는 utun에는 IPv4 주소가 없다.
    static func vpnName() -> String? {
        all().first { $0.kind == .vpn && $0.subnet.address.count == 4 }?.name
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

    /// 이름보다 기능을 먼저 본다. TN3179가 권하는 방법이다. 터널은 밑에 깔린 인터페이스의 기능을 대답하므로 이름으로 가린다.
    private static func kind(of name: String, control: Int32) -> Kind? {
        if name.hasPrefix("utun") { return .vpn }
        if name.hasPrefix("ipsec") { return nil }  // VPN이 없어도 통화용으로 있을 수 있다.
        // struct ifreq: 이름 16바이트, 이어지는 16바이트의 앞 4바이트로 종류가 돌아온다.
        var request = [UInt8](repeating: 0, count: 32)
        request.replaceSubrange(0..<name.utf8.count, with: name.utf8)
        // SIOCGIFFUNCTIONALTYPE = _IOWR('i', 173, struct ifreq). 계산식 매크로라 Swift에는 보이지 않는다.
        let kind = ioctl(control, 0xc020_69ad, &request) == 0 ? request[16] : 0
        switch kind {
        case 1: return nil        // IFRTYPE_FUNCTIONAL_LOOPBACK
        case 2: return .wired     // IFRTYPE_FUNCTIONAL_WIRED
        case 3: return .wifi      // IFRTYPE_FUNCTIONAL_WIFI_INFRA
        case 5: return .cellular  // IFRTYPE_FUNCTIONAL_CELLULAR
        default: break
        }
        if name == "en0" { return .wifi }  // iPhone의 Wi-Fi는 언제나 en0이다.
        return name.hasPrefix("pdp_ip") ? .cellular : .other
    }
}
