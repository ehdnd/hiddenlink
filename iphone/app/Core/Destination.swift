import Foundation

/// SOCKS5와 UoT가 함께 쓰는 목적지.
struct Destination: Hashable {
    enum Host: Hashable {
        case ipv4([UInt8])
        case ipv6([UInt8])
        case name(String)
    }

    var host: Host
    var port: UInt16
}

struct Subnet: Hashable {
    static let loopback = Subnet(address: [127, 0, 0, 0], mask: [255, 0, 0, 0])

    var address: [UInt8]
    var mask: [UInt8]

    var prefixLength: Int { mask.reduce(0) { $0 + $1.nonzeroBitCount } }

    func contains(_ other: [UInt8]) -> Bool {
        other.count == address.count
            && address.indices.allSatisfy { (address[$0] ^ other[$0]) & mask[$0] == 0 }
    }
}

extension [Subnet] {
    /// 이 iPhone의 주소와 대역 가운데 peer가 있는 대역에서 쓰는 이 iPhone의 주소. 대역이 겹치면 시스템이 길을 고를 때처럼 좁은 쪽이다.
    func ownAddress(facing peer: [UInt8]) -> [UInt8]? {
        filter { $0.contains(peer) }.max { $0.prefixLength < $1.prefixLength }?.address
    }
}

extension Destination.Host {
    /// 도메인 자리에 적힌 IP 주소와 IPv4 매핑 IPv6 주소(::ffff:1.2.3.4)를 실제 주소로 바꾼 값.
    var normalized: Destination.Host {
        switch self {
        case .ipv4:
            return self
        case .ipv6(let bytes):
            let isMapped = bytes[..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
            return isMapped ? .ipv4(Array(bytes[12...])) : self
        case .name(let name):
            // inet_aton은 "127.1"처럼 줄여 쓴 주소까지 시스템 해석기와 같은 규칙으로 읽는다.
            var ipv4 = in_addr()
            if inet_aton(name, &ipv4) != 0 {
                return .ipv4(withUnsafeBytes(of: ipv4) { Array($0) })
            }
            var ipv6 = in6_addr()
            if inet_pton(AF_INET6, String(name.prefix { $0 != "%" }), &ipv6) == 1 {
                return Destination.Host.ipv6(withUnsafeBytes(of: ipv6) { Array($0) }).normalized
            }
            return self
        }
    }

    /// 인터넷이 아니라 이 iPhone이나 탭과 함께 쓰는 Wi-Fi 안쪽을 가리키는지.
    func isLocal(subnets: [Subnet]) -> Bool {
        switch normalized {
        case .ipv4(let bytes):
            return bytes[0] == 0
                || bytes[0] == 127
                || (bytes[0] == 169 && bytes[1] == 254)
                || bytes[0] >= 224
                || subnets.contains { $0.contains(bytes) }
        case .ipv6(let bytes):
            return (bytes[..<15].allSatisfy { $0 == 0 } && bytes[15] <= 1)
                || (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80)
                || bytes[0] == 0xff
                || subnets.contains { $0.contains(bytes) }
        case .name(let name):
            // .local은 Wi-Fi에서 찾는 이름이라 "로컬 네트워크" 권한 창까지 띄운다 (TN3179).
            let labels = name.lowercased().split(separator: ".")
            return labels.isEmpty || labels.last == "localhost" || labels.last == "local"
        }
    }
}
