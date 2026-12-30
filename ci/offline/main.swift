// 실험: 주소가 사라졌다 돌아오면, 받아 둔 연결이 살아 있는가.
import Foundation
import Network

setvbuf(stdout, nil, _IOLBF, 0)
let queue = DispatchQueue(label: "probe")
func log(_ text: String) {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
    print(f.string(from: Date()), "[아이폰]", text)
}
var names = [UInt16: String](), count = 0
func listen(_ port: UInt16, _ name: String, _ serve: @escaping (NWConnection) -> Void) -> NWListener {
    let tcp = NWProtocolTCP.Options(); tcp.noDelay = true; tcp.enableKeepalive = true
    tcp.keepaliveIdle = 60; tcp.keepaliveInterval = 15; tcp.keepaliveCount = 4
    let p = NWParameters(tls: nil, tcp: tcp); p.allowLocalEndpointReuse = true
    let l = try! NWListener(using: p, on: NWEndpoint.Port(rawValue: port)!)
    l.stateUpdateHandler = { log("수신 \(name): \($0)") }
    l.newConnectionHandler = { c in
        count += 1; let id = "\(name) #\(count)"
        c.stateUpdateHandler = { log("\(id): \($0)") }
        c.viabilityUpdateHandler = { log("\(id): 쓸 수 있음=\($0)") }
        c.pathUpdateHandler = { log("\(id): 길 \($0.status) \($0.availableInterfaces.map(\.name))") }
        c.start(queue: queue); serve(c)
    }
    l.start(queue: queue)
    return l
}
func echo(_ c: NWConnection) {
    c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, error in
        if let error { log("읽기 실패 \(error)"); return }
        c.send(content: data, completion: .contentProcessed { error in
            if let error { log("쓰기 실패 \(error)") } else if !done { echo(c) }
        })
    }
}
func push(_ c: NWConnection, from n: UInt64) {
    var chunk = Data(); for i in n..<(n + 2048) { withUnsafeBytes(of: i.littleEndian) { chunk.append(contentsOf: $0) } }
    c.send(content: chunk, completion: .contentProcessed { error in
        if let error { log("쓰기 실패 \(error)"); return }
        queue.asyncAfter(deadline: .now() + .milliseconds(10)) { push(c, from: n + 2048) }
    })
}
let listeners = [listen(8001, "주고받기", echo), listen(8002, "내려받기") { push($0, from: 0) }]
RunLoop.main.run(until: Date().addingTimeInterval(Double(CommandLine.arguments[1])!))
