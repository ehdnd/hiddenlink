import CryptoKit
import Foundation
import Network
import Security

// Temporary: how does Network.framework behave here?
setvbuf(stdout, nil, _IOLBF, 0)
let began = ContinuousClock.now
func say(_ text: String) {
    let ms = Int((ContinuousClock.now - began) / .milliseconds(1))
    print("[\(ms)] \(text)")
}
let pin = CommandLine.arguments[1]
let seconds = Double(CommandLine.arguments[2])!
let queue = DispatchQueue(label: "probe")

func nearby(_ parameters: NWParameters) -> NWParameters {
    parameters.includePeerToPeer = true
    parameters.prohibitedInterfaceTypes = [.cellular]
    return parameters
}

func parameters(rightPin: Bool, serverName: String?) -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 30
    tcp.keepaliveInterval = 5
    tcp.keepaliveCount = 3
    let tls = NWProtocolTLS.Options()
    let options = tls.securityProtocolOptions
    sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
    sec_protocol_options_set_tls_resumption_enabled(options, false)
    sec_protocol_options_set_tls_tickets_enabled(options, false)
    if let serverName { sec_protocol_options_set_tls_server_name(options, serverName) }
    sec_protocol_options_set_verify_block(options, { _, trust, complete in
        let trust = sec_trust_copy_ref(trust).takeRetainedValue()
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let first = chain.first,
              let key = SecCertificateCopyKey(first), let point = SecKeyCopyExternalRepresentation(key, nil) as Data? else {
            say("  verify: no key")
            return complete(false)
        }
        let hash = SHA256.hash(data: point).map { String(format: "%02x", $0) }.joined()
        say("  verify: \(point.count) bytes, matches \(hash == pin)")
        complete(hash == pin && rightPin)
    }, queue)
    return nearby(NWParameters(tls: tls, tcp: tcp))
}

final class Dial {
    static var all: [Dial] = []
    let connection: NWConnection
    let label: String
    let start = ContinuousClock.now

    init(_ label: String, to endpoint: NWEndpoint, mode: String, rightPin: Bool = true, serverName: String? = nil,
         onReady: ((NWEndpoint?) -> Void)? = nil) {
        self.label = label
        connection = NWConnection(to: endpoint, using: parameters(rightPin: rightPin, serverName: serverName))
        Self.all.append(self)
        connection.viabilityUpdateHandler = { [self] in say("\(label): viable \($0)") }
        connection.betterPathUpdateHandler = { [self] in say("\(label): better path \($0)") }
        connection.stateUpdateHandler = { [self] state in
            let ms = Int((ContinuousClock.now - start) / .milliseconds(1))
            say("\(label): \(state) after \(ms) ms")
            guard case .ready = state else { return }
            say("\(label): path \(connection.currentPath?.debugDescription ?? "none") remote \(String(describing: connection.currentPath?.remoteEndpoint)) interfaces \(connection.currentPath?.availableInterfaces ?? [])")
            if case .hostPort(.ipv6(let address), _)? = connection.currentPath?.remoteEndpoint { say("\(label): ipv6 interface \(String(describing: address.interface))") }
            var hello = Data([1]) + Data(mode.utf8)
            hello.append(Data(count: 33 - hello.count))
            connection.send(content: hello, completion: .contentProcessed { say("\(label): hello sent, \(String(describing: $0))") })
            read()
            onReady?(connection.currentPath?.remoteEndpoint)
        }
        connection.start(queue: queue)
    }

    func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, context, isComplete, error in
            say("\(label): received \(data.map { "\($0.count) bytes" } ?? "nil") complete \(isComplete) error \(String(describing: error)) state \(connection.state)")
            if !isComplete && error == nil { read() }
        }
    }
}

var known: Set<NWEndpoint> = []
var address: NWEndpoint?
func browse() -> NWBrowser {
    let browser = NWBrowser(for: .bonjour(type: "_hiddenlink-tab._tcp", domain: "local"), using: nearby(NWParameters()))
    browser.stateUpdateHandler = { say("browser: \($0)") }
    browser.browseResultsChangedHandler = { results, changes in
        for change in changes { say("browser: \(change)") }
        for result in results where known.insert(result.endpoint).inserted {
            say("browser: new \(result.endpoint) on \(result.interfaces)")
            Dial("name\(known.count)", to: result.endpoint, mode: "hold") { remote in
                guard let remote else { return }
                address = remote
                Dial("address\(known.count)", to: remote, mode: "hold")
            }
        }
    }
    browser.start(queue: queue)
    return browser
}
var browser = browse()
queue.asyncAfter(deadline: .now() + 6) {
    guard let address, let name = known.first else { return say("nothing found") }
    Dial("with a server name", to: address, mode: "hold", serverName: "hiddenlink")
    Dial("wrong pin by address", to: address, mode: "hold", rightPin: false)
    Dial("wrong pin by name", to: name, mode: "hold", rightPin: false)
    Dial("closed port", to: .hostPort(host: "127.0.0.1", port: 9), mode: "hold")
    Dial("peer closes after the hello", to: address, mode: "close")
    Dial("peer says goodbye after the hello", to: address, mode: "unwrap")
    Dial("peer resets after the hello", to: address, mode: "reset")
    Dial("peer talks", to: address, mode: "talk")
    Dial("peer talks and closes", to: address, mode: "talkclose")
    Dial("no such name", to: .service(name: "nobody", type: "_hiddenlink-tab._tcp", domain: "local", interface: nil), mode: "hold")
    Dial("nobody there", to: .hostPort(host: "192.0.2.1", port: 9), mode: "hold")
    let forced = Dial("we reset", to: address, mode: "watch")
    let ended = Dial("we cancel", to: address, mode: "watch")
    let finished = Dial("we finish", to: address, mode: "watch")
    queue.asyncAfter(deadline: .now() + 1) {
        forced.connection.forceCancel()
        ended.connection.cancel()
        finished.connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { say("finish: \(String(describing: $0))") })
    }
}
queue.asyncAfter(deadline: .now() + 9) {
    say("another browser")
    browser.cancel()
    known = []
    browser = browse()
}
queue.asyncAfter(deadline: .now() + seconds) {
    for dial in Dial.all { say("\(dial.label): at the end \(dial.connection.state)") }
    exit(0)
}
dispatchMain()
