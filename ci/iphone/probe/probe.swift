// probe <interface> <seconds> <every>: how NWConnections over that interface do, again and again.
import Foundation
import Network
import dnssd

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = CommandLine.arguments
let name = arguments[1]
let duration = Double(arguments[2])!
let every = Double(arguments[3])!
let limit = Double(arguments.count > 4 ? arguments[4] : "12")!
guard let interface = IPv6Address("fe80::1%\(name)")?.interface else { fatalError("no interface \(name)") }
let queue = DispatchQueue(label: "probe")
let epoch = Date()

func now() -> String { String(format: "%.3f", Date().timeIntervalSince(epoch)) }
func since(_ date: Date) -> String { String(format: "%.0fms", Date().timeIntervalSince(date) * 1000) }

var alive: [NWConnection] = []
func attempt(_ round: Int, _ what: String, _ host: NWEndpoint.Host, _ port: NWEndpoint.Port, pinned: Bool = true) {
    let parameters = NWParameters.tcp
    if pinned { parameters.requiredInterface = interface }
    parameters.preferNoProxies = true
    let connection = NWConnection(host: host, port: port, using: parameters)
    let began = Date()
    var notes: [String] = []
    var isOver = false
    func finish(_ result: String) {
        guard !isOver else { return }
        isOver = true
        print("\(now()) #\(round) \(what): \(result) \(since(began)) [\(notes.joined(separator: "; "))]")
        connection.cancel()
        alive.removeAll { $0 === connection }
    }
    connection.stateUpdateHandler = { state in
        switch state {
        case .ready: finish("READY via \(connection.currentPath?.remoteEndpoint.map { "\($0)" } ?? "?")")
        case .waiting(let error): notes.append("waiting \(error) at \(since(began)), path \(connection.currentPath?.debugDescription ?? "nil")")
        case .failed(let error): finish("FAILED \(error)")
        case .preparing: notes.append("preparing at \(since(began))")
        default: break
        }
    }
    alive.append(connection)
    connection.start(queue: queue)
    queue.asyncAfter(deadline: .now() + limit) { finish("NOTHING") }
}

final class Lookup {
    var ref: DNSServiceRef?
    let began = Date()
    let round: Int
    var isOver = false
    init(_ round: Int) { self.round = round }
}
var lookups: [Lookup] = []
func lookUp(_ round: Int) {
    let lookup = Lookup(round)
    lookups.append(lookup)
    let context = Unmanaged.passUnretained(lookup).toOpaque()
    let error = DNSServiceGetAddrInfo(&lookup.ref, 0, UInt32(interface.index), DNSServiceProtocol(kDNSServiceProtocol_IPv6),
                                      "ipv4only.arpa", { _, flags, index, error, _, address, ttl, context in
        let lookup = Unmanaged<Lookup>.fromOpaque(context!).takeUnretainedValue()
        var text = "error \(error)"
        if error == 0, let address, address.pointee.sa_family == sa_family_t(AF_INET6) {
            var buffer = [CChar](repeating: 0, count: 64)
            getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, 64, nil, 0, NI_NUMERICHOST)
            text = String(cString: buffer)
        }
        print("\(now()) #\(lookup.round) DNSServiceGetAddrInfo: \(text) on \(index) ttl \(ttl) \(since(lookup.began))")
        lookup.isOver = true
    }, context)
    guard error == 0, let ref = lookup.ref else { return print("\(now()) #\(round) DNSServiceGetAddrInfo cannot start: \(error)") }
    DNSServiceSetDispatchQueue(ref, queue)
    queue.asyncAfter(deadline: .now() + limit) {
        if !lookup.isOver { print("\(now()) #\(round) DNSServiceGetAddrInfo: NOTHING") }
        DNSServiceRefDeallocate(ref)
    }
}

let monitor = NWPathMonitor()
monitor.pathUpdateHandler = { print("\(now()) system path: \($0.debugDescription) v4 \($0.supportsIPv4) v6 \($0.supportsIPv6) dns \($0.supportsDNS)") }
monitor.start(queue: queue)

var round = 0
func next() {
    round += 1
    attempt(round, "literal 8.8.8.8:53", "8.8.8.8", 53)
    attempt(round, "literal 1.1.1.1:443", "1.1.1.1", 443)
    attempt(round, "silent 9.9.9.9:53", "9.9.9.9", 53)
    attempt(round, "name captive.apple.com:80", "captive.apple.com", 80)
    attempt(round, "built [2001:db8:6464::808:808]:53", "2001:db8:6464::808:808", 53)
    lookUp(round)
    queue.asyncAfter(deadline: .now() + every) { next() }
}
queue.async { next() }
DispatchQueue.main.asyncAfter(deadline: .now() + duration) { exit(0) }
dispatchMain()
