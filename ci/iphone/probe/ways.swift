// ways <interface> <rounds> <limit>: the same destinations, by the kind of interface and by the interface itself.
import Foundation
import Network

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = CommandLine.arguments
let name = arguments[1]
let rounds = Int(arguments[2])!
let limit = Double(arguments[3])!
guard let interface = IPv6Address("fe80::1%\(name)")?.interface else { fatalError("no interface \(name)") }
let queue = DispatchQueue(label: "probe")
let epoch = Date()
let clock = DateFormatter(); clock.dateFormat = "HH:mm:ss.SSS"

func now() -> String { clock.string(from: Date()) }
func since(_ date: Date) -> String { String(format: "%.0fms", Date().timeIntervalSince(date) * 1000) }

enum Way: String, CaseIterable { case type, pinned, prohibiting }
var alive: [NWConnection] = []
let group = DispatchGroup()

func attempt(_ round: Int, _ way: Way, _ what: String, _ host: NWEndpoint.Host, _ port: NWEndpoint.Port, udp: Bool = false) {
    let parameters: NWParameters = udp ? .udp : .tcp
    switch way {
    case .type: parameters.requiredInterfaceType = .other
    case .pinned: parameters.requiredInterface = interface
    case .prohibiting: parameters.prohibitedInterfaceTypes = [.wifi, .wiredEthernet, .loopback]
    }
    parameters.preferNoProxies = true
    let connection = NWConnection(host: host, port: port, using: parameters)
    let began = Date()
    var notes: [String] = []
    var isOver = false
    group.enter()
    func finish(_ result: String) {
        guard !isOver else { return }
        isOver = true
        print("\(now()) #\(round) [\(way)] \(what): \(result) \(since(began)) [\(notes.joined(separator: "; "))]")
        connection.cancel()
        alive.removeAll { $0 === connection }
        group.leave()
    }
    connection.stateUpdateHandler = { state in
        switch state {
        case .ready: finish("READY via \(connection.currentPath?.remoteEndpoint.map { "\($0)" } ?? "?") on \(connection.currentPath?.availableInterfaces.map(\.name) ?? [])")
        case .waiting(let error): notes.append("waiting \(error) at \(since(began)), path \(connection.currentPath?.debugDescription ?? "nil")")
        case .failed(let error): finish("FAILED \(error)")
        case .preparing: notes.append("preparing at \(since(began))")
        default: break
        }
    }
    connection.pathUpdateHandler = { notes.append("path at \(since(began)): \($0.debugDescription)") }
    alive.append(connection)
    connection.start(queue: queue)
    queue.asyncAfter(deadline: .now() + limit) { finish("NOTHING") }
}

for (label, monitor) in [("any", NWPathMonitor()), ("other", NWPathMonitor(requiredInterfaceType: .other))] {
    monitor.pathUpdateHandler = { print("\(now()) path of \(label): \($0.debugDescription), \($0.availableInterfaces.map(\.name))") }
    monitor.start(queue: queue)
}

func next(_ round: Int) {
    guard round <= rounds else { exit(0) }
    // One way after the other, so that the log of the system tells whose question went where.
    let ways: [Way] = round % 2 == 1 ? [.type, .prohibiting, .pinned] : [.pinned, .type, .prohibiting]
    func step(_ number: Int) {
        guard number < ways.count else { return queue.asyncAfter(deadline: .now() + 1) { next(round + 1) } }
        print("\(now()) #\(round) \(ways[number]) begins")
        attempt(round, ways[number], "literal 8.8.8.8:53", "8.8.8.8", 53)
        attempt(round, ways[number], "udp 8.8.4.4:53", "8.8.4.4", 53, udp: true)
        attempt(round, ways[number], "name captive.apple.com:80", "captive.apple.com", 80)
        group.notify(queue: queue) { step(number + 1) }
    }
    step(0)
}
queue.asyncAfter(deadline: .now() + 1) { next(1) }
dispatchMain()
