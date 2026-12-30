// 실험: 네트워크가 하나도 없어졌다가 돌아올 때 NWListener가 어떻게 되는지 본다.
import Foundation
import Network

setvbuf(stdout, nil, _IOLBF, 0)
let queue = DispatchQueue(label: "probe")
func log(_ text: String) {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
    print(f.string(from: Date()), text)
}

func options() -> NWParameters {
    let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
    let p = NWParameters(tls: nil, tcp: tcp)
    p.allowLocalEndpointReuse = true
    return p
}

final class Probe {
    let name: String, port: UInt16, closesOnWaiting: Bool, make: (NWEndpoint.Port) throws -> NWListener
    var listener: NWListener?, held: [NWConnection] = []
    init(_ name: String, _ port: UInt16, closesOnWaiting: Bool = false, _ make: @escaping (NWEndpoint.Port) throws -> NWListener) {
        self.name = name; self.port = port; self.closesOnWaiting = closesOnWaiting; self.make = make
    }
    func open() {
        guard listener == nil else { return }
        do {
            let l = try make(NWEndpoint.Port(rawValue: port)!)
            l.stateUpdateHandler = { [weak self, weak l] state in
                guard let self, let l, l === self.listener else { return }
                log("상태 \(self.name): \(state)")
                if self.closesOnWaiting, case .waiting = state { l.cancel(); self.listener = nil }
                if case .failed = state { l.cancel(); self.listener = nil }
            }
            l.newConnectionHandler = { c in c.cancel() }
            l.start(queue: queue)
            listener = l
        } catch { log("상태 \(name): 만들지 못함 \(error)") }
    }
}

func unbound(_ port: NWEndpoint.Port) throws -> NWListener { try NWListener(using: options(), on: port) }
func bound(_ host: NWEndpoint.Host) -> (NWEndpoint.Port) throws -> NWListener {
    { port in let p = options(); p.requiredLocalEndpoint = .hostPort(host: host, port: port); return try NWListener(using: p) }
}
func localOnly(_ port: NWEndpoint.Port) throws -> NWListener { let p = options(); p.acceptLocalOnly = true; return try NWListener(using: p, on: port) }

let early = [
    Probe("묶지 않음", 8001, unbound),
    Probe("묶지 않음, waiting이면 닫고 1초마다 다시(2.0)", 8002, closesOnWaiting: true, unbound),
    Probe("0.0.0.0에 묶음", 8003, bound(.ipv4(.any))),
    Probe("127.0.0.1에 묶음", 8004, bound(.ipv4(.loopback))),
    Probe("acceptLocalOnly", 8005, localOnly),
]
let late = [
    Probe("끊긴 뒤 엶: 묶지 않음", 8011, unbound),
    Probe("끊긴 뒤 엶: 0.0.0.0에 묶음", 8013, bound(.ipv4(.any))),
    Probe("끊긴 뒤 엶: 127.0.0.1에 묶음", 8014, bound(.ipv4(.loopback))),
    Probe("끊긴 뒤 엶: acceptLocalOnly", 8015, localOnly),
    Probe("끊긴 뒤 엶: 172.20.10.1에 묶음", 8016, bound(.ipv4(IPv4Address("172.20.10.1")!))),
]

/// 시스템의 소켓으로 접속해 본다. nil이면 됨.
func connectError(_ host: String, _ port: UInt16) -> Int32? {
    let fd = socket(AF_INET, SOCK_STREAM, 0); defer { close(fd) }
    _ = fcntl(fd, F_SETFL, O_NONBLOCK)
    var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
    a.sin_port = port.bigEndian; inet_pton(AF_INET, host, &a.sin_addr)
    let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    if r == 0 { return nil }
    guard errno == EINPROGRESS else { return errno }
    var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    guard poll(&p, 1, 300) > 0 else { return ETIMEDOUT }
    var e: Int32 = 0; var n = socklen_t(4); getsockopt(fd, SOL_SOCKET, SO_ERROR, &e, &n)
    return e == 0 ? nil : e
}

let monitor = NWPathMonitor()
monitor.pathUpdateHandler = { p in log("길: \(p.status) \(p.availableInterfaces.map(\.name))") }
monitor.start(queue: queue)

queue.sync { early.forEach { $0.open() } }
let timer = DispatchSource.makeTimerSource(queue: queue)
timer.schedule(deadline: .now() + 1, repeating: 1)
timer.setEventHandler { early.filter { $0.closesOnWaiting }.forEach { $0.open() } }
timer.resume()

// 셸이 파일을 만들면 늦게 여는 것들을 연다.
var seen: [String: String] = [:]
let end = Date().addingTimeInterval(Double(CommandLine.arguments[1])!)
var opened = false
while Date() < end {
    if !opened, FileManager.default.fileExists(atPath: CommandLine.arguments[2]) { opened = true; queue.sync { late.forEach { $0.open() } } }
    for p in early + (opened ? late : []) {
        for host in ["127.0.0.1", "172.20.10.1"] {
            let e = connectError(host, p.port)
            let text = e.map { String(cString: strerror($0)) } ?? "됨"
            let key = "\(p.name) ← \(host)"
            if seen[key] != text { seen[key] = text; log("접속 \(key): \(text)") }
        }
    }
    usleep(200_000)
}
