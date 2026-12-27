import Foundation
import Network
import Darwin

setbuf(stdout, nil)
let queue = DispatchQueue(label: "diag")
func own() -> String {
    var list: UnsafeMutablePointer<ifaddrs>?; getifaddrs(&list); defer { freeifaddrs(list) }
    var p = list
    while let i = p {
        if let a = i.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET), String(cString: i.pointee.ifa_name).hasPrefix("en") {
            var s = [CChar](repeating: 0, count: 64)
            getnameinfo(a, socklen_t(a.pointee.sa_len), &s, 64, nil, 0, NI_NUMERICHOST)
            return String(cString: s)
        }
        p = i.pointee.ifa_next
    }
    return "127.0.0.1"
}
/// 받은 데이터그램의 출발 주소를 돌려주는 목적지
final class Target {
    let fd = socket(AF_INET, SOCK_DGRAM, 0); var port: UInt16 = 0
    init(_ ip: String) {
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_len = 16; inet_pton(AF_INET, ip, &a.sin_addr)
        _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, 16) } }
        var n = socklen_t(16)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &n) } }
        port = UInt16(bigEndian: a.sin_port)
        let mine = fd
        Thread.detachNewThread {
            var b = [UInt8](repeating: 0, count: 2048); var f = sockaddr_in(); var n = socklen_t(16)
            while true {
                let c = withUnsafeMutablePointer(to: &f) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(mine, &b, 2048, 0, $0, &n) } }
                if c < 0 { return }
                let text = "\(UInt16(bigEndian: f.sin_port))"
                _ = withUnsafePointer(to: &f) { q in q.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(mine, text, text.utf8.count, 0, $0, 16) } }
            }
        }
    }
}
let ip = own()
print("own \(ip), targets there")
let monitor = NWPathMonitor()
monitor.pathUpdateHandler = { print("path \($0.status) v4=\($0.supportsIPv4) v6=\($0.supportsIPv6) interfaces=\($0.availableInterfaces)") }
monitor.start(queue: queue); usleep(700_000)

func trial(_ name: String, host: NWEndpoint.Host?, reuse: Bool, gap: useconds_t = 300_000, ownPort: Bool = true) {
    let port = NWEndpoint.Port(rawValue: .random(in: 49152...65535))!
    print("== \(name), port \(port)")
    var kept: [NWConnection] = []
    for i in 0..<3 {
        let t = Target(ip)
        let p = NWParameters(dtls: nil, udp: NWProtocolUDP.Options())
        p.allowLocalEndpointReuse = reuse
        if let host, ownPort { p.requiredLocalEndpoint = .hostPort(host: host, port: port) }
        p.preferNoProxies = true
        let c = NWConnection(host: .init(ip), port: .init(rawValue: t.port)!, using: p)
        c.stateUpdateHandler = { s in print("  \(i) \(s) local=\(c.currentPath?.localEndpoint.map { "\($0)" } ?? "-")") }
        c.start(queue: queue)
        c.send(content: Data("x".utf8), completion: .contentProcessed { if let e = $0 { print("  \(i) send \(e)") } })
        c.receiveMessage { d, _, _, e in print("  \(i) seen from port \(d.map { String(decoding: $0, as: UTF8.self) } ?? "none") \(e.map { "\($0)" } ?? "")") }
        kept.append(c); usleep(gap)
    }
    usleep(700_000); kept.forEach { $0.cancel() }; usleep(200_000)
}
trial("any, reuse (now)", host: .ipv4(.any), reuse: true)
trial("own address, reuse", host: .init(ip), reuse: true)
trial("any, no reuse", host: .ipv4(.any), reuse: false)
trial("no fixed port", host: nil, reuse: true)

func plain(_ name: String, bound: Bool) {
    print("== \(name)")
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    var index = if_nametoindex("en0")
    if bound { print("  IP_BOUND_IF \(setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, 4))") }
    var tv = timeval(tv_sec: 1, tv_usec: 0); setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, 16)
    for i in 0..<3 {
        let t = Target(ip)
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_len = 16; a.sin_port = t.port.bigEndian; inet_pton(AF_INET, ip, &a.sin_addr)
        let s = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, "x", 1, 0, $0, 16) } }
        let e = errno
        var b = [UInt8](repeating: 0, count: 64)
        let c = recv(fd, &b, 64, 0)
        print("  \(i) sent \(s) errno \(s < 0 ? e : 0) seen from port \(c > 0 ? String(decoding: b[..<c], as: UTF8.self) : "none")")
    }
    close(fd)
}
plain("one plain socket", bound: false)
plain("one plain socket bound to en0", bound: true)
