import Foundation

/// IPv6만 주는 통신사의 NAT64 (RFC 6052). IPv4 주소를 이 대역의 IPv6 주소로 적어 보내면 통신사가 그 IPv4 주소로 이어 준다.
struct Nat64: Hashable {
    /// 대역을 따로 정하지 않은 통신사가 쓰는 64:ff9b::/96.
    static let wellKnown = Nat64(network: [0, 0x64, 0xff, 0x9b] + [UInt8](repeating: 0, count: 12), length: 96)

    /// 대역의 첫 주소.
    private let network: [UInt8]
    private let length: Int

    private init(network: [UInt8], length: Int) {
        self.network = network
        self.length = length
    }

    /// IPv4 주소와 통신사가 그것을 적은 IPv6 주소에서 대역을 알아낸다.
    init?(from translated: [UInt8], for address: [UInt8]) {
        let candidates = [96, 64, 56, 48, 40, 32].map { length in
            Nat64(network: translated.enumerated().map { $0.offset < length / 8 ? $0.element : 0 }, length: length)
        }
        guard let found = candidates.first(where: { $0.translate(address) == translated }) else { return nil }
        self = found
    }

    /// 이 통신사에서 해 볼 대역들. 다른 통신사로 옮겨 왔을 수도 있어서, 배운 것이 있어도 표준 대역을 빼지 않는다.
    var guesses: [Nat64] { self == .wellKnown ? [self] : [self, .wellKnown] }

    func translate(_ address: [UInt8]) -> [UInt8] {
        var translated = network
        // 아홉째 바이트는 늘 비워 둔다.
        for (position, byte) in zip((length / 8..<16).filter { $0 != 8 }, address) { translated[position] = byte }
        return translated
    }
}
