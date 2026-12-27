import Darwin
import Foundation

/// 탭이 시킨 만큼 UDP 꾸러미를 한꺼번에 보낸다. 꾸러미의 앞 두 바이트는 시킨 일의 번호이고 다음 네 바이트는 몇 번째인지다.
struct LabBurst {
    struct Result: Encodable {
        var sent = 0
        /// 보낼 줄이 차서 1밀리초씩 기다린 횟수.
        var full = 0
        var ms = 0
        var error: String?
    }

    static let headerSize = 6
    /// 이만큼 지나도 줄이 비지 않으면 그만둔다.
    private static let patience: UInt64 = 3_000_000_000
    /// 탭은 답을 20초까지만 기다린다.
    private static let longest: UInt64 = 8_000_000_000

    var id: UInt16
    var count: Int
    var size: Int
    /// SO_NET_SERVICE_TYPE. 0이 보통이다.
    var service: Int32
    /// 받는 곳을 먼저 정해 두고 보낼지.
    var isConnected: Bool

    static func place(_ address: [UInt8], port: UInt16, scope: UInt32) -> sockaddr_in6 {
        var place = sockaddr_in6()
        place.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        place.sin6_family = sa_family_t(AF_INET6)
        place.sin6_port = port.bigEndian
        place.sin6_scope_id = scope
        withUnsafeMutableBytes(of: &place.sin6_addr) { $0.copyBytes(from: address) }
        return place
    }

    func datagram(_ number: Int) -> Data {
        var data = Data(count: max(size, Self.headerSize))
        data.replaceSubrange(0..<2, with: withUnsafeBytes(of: id.bigEndian) { Data($0) })
        data.replaceSubrange(2..<6, with: withUnsafeBytes(of: UInt32(number).bigEndian) { Data($0) })
        return data
    }

    /// 다 보내거나 못 보내게 될 때까지 돌아오지 않는다.
    func send(to place: sockaddr_in6, through interface: UInt32) -> Result {
        var result = Result()
        let start = DispatchTime.now().uptimeNanoseconds
        let descriptor = socket(AF_INET6, SOCK_DGRAM, 0)
        result.error = prepare(descriptor, place, interface)
        if result.error == nil { pour(into: descriptor, place, &result) }
        if descriptor >= 0 { Darwin.close(descriptor) }
        result.ms = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        return result
    }

    private func pour(into descriptor: Int32, _ place: sockaddr_in6, _ result: inout Result) {
        let start = DispatchTime.now().uptimeNanoseconds
        var stuckSince: UInt64?
        while result.sent < count {
            guard DispatchTime.now().uptimeNanoseconds - start < Self.longest else {
                result.error = "8초 안에 다 보내지 못함"
                return
            }
            let data = datagram(result.sent)
            let sent = data.withUnsafeBytes { bytes in
                isConnected ? Darwin.send(descriptor, bytes.baseAddress, bytes.count, 0)
                    : Self.with(place) { sendto(descriptor, bytes.baseAddress, bytes.count, 0, $0, $1) }
            }
            if sent == data.count {
                result.sent += 1
                stuckSince = nil
                continue
            }
            let code = errno
            let now = DispatchTime.now().uptimeNanoseconds
            guard code == ENOBUFS || code == EAGAIN, now - (stuckSince ?? now) < Self.patience else {
                result.error = Self.describe(code)
                return
            }
            stuckSince = stuckSince ?? now
            result.full += 1
            usleep(1_000)
        }
    }

    private func prepare(_ descriptor: Int32, _ place: sockaddr_in6, _ interface: UInt32) -> String? {
        let isGroup = withUnsafeBytes(of: place.sin6_addr) { $0[0] == 0xff }
        var options: [(level: Int32, name: Int32, value: Int32, label: String)] = [
            (Int32(IPPROTO_IPV6), IPV6_V6ONLY, 0, "V6ONLY"),
            (Int32(IPPROTO_IPV6), IPV6_BOUND_IF, Int32(bitPattern: interface), "BOUND_IF"),
            (SOL_SOCKET, SO_NOSIGPIPE, 1, "NOSIGPIPE"),
        ]
        if service != 0 { options.append((SOL_SOCKET, SO_NET_SERVICE_TYPE, service, "NET_SERVICE_TYPE")) }
        if isGroup {
            options.append((Int32(IPPROTO_IPV6), IPV6_MULTICAST_IF, Int32(bitPattern: interface), "MULTICAST_IF"))
            options.append((Int32(IPPROTO_IPV6), IPV6_MULTICAST_HOPS, 1, "MULTICAST_HOPS"))
        }
        for option in options {
            var value = option.value
            guard setsockopt(descriptor, option.level, option.name, &value, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                return "\(option.label): \(Self.describe(errno))"
            }
        }
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else { return Self.describe(errno) }
        if isConnected, Self.with(place, { connect(descriptor, $0, $1) }) != 0 { return "connect: \(Self.describe(errno))" }
        return nil
    }

    private static func with<Answer>(_ place: sockaddr_in6, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Answer) -> Answer {
        withUnsafePointer(to: place) { place in
            place.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
    }

    private static func describe(_ code: Int32) -> String {
        "\(code) \(String(cString: strerror(code)))"
    }
}
