import Foundation
import Network

/// 셀룰러로 정말 나갈 수 있는지 여러 길과 상대로 해 보고 글로 정리한다. 주소와 연결 코드는 적지 않는다.
final class CellularCheck: @unchecked Sendable {
    private struct Target {
        var name: String
        var host: NWEndpoint.Host
        var port: NWEndpoint.Port
        var parameters: () -> NWParameters
        /// 연결된 뒤 보낼 것. 답이 와야 된 것으로 본다. 없으면 연결만 본다.
        var question: Data?
    }

    /// captive.apple.com의 A 레코드를 묻는 DNS 질의.
    private static let query = Data([0x48, 0x4c, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0])
        + ["captive", "apple", "com"].reduce(Data()) { $0 + [UInt8($1.utf8.count)] + Data($1.utf8) }
        + Data([0, 0, 1, 0, 1])

    /// 앞의 둘은 탭이 인터넷이 되는지 볼 때 쓰는 상대다.
    private static let targets = [
        Target(name: "DNS 1.1.1.1", host: "1.1.1.1", port: 53, parameters: { .tcp }, question: Data([0, UInt8(query.count)]) + query),
        Target(name: "DNS 8.8.8.8", host: "8.8.8.8", port: 53, parameters: { .tcp }, question: Data([0, UInt8(query.count)]) + query),
        Target(name: "DNS 1.1.1.1 UDP", host: "1.1.1.1", port: 53, parameters: { .udp }, question: query),
        Target(name: "1.1.1.1:443", host: "1.1.1.1", port: 443, parameters: { .tcp }),
        Target(name: "captive.apple.com:80", host: "captive.apple.com", port: 80, parameters: { .tcp }),
    ]
    private static let limit = 6.0

    private let queue = DispatchQueue(label: "app.hiddenlink.check", qos: .userInitiated)
    private let monitor = NWPathMonitor(requiredInterfaceType: .cellular)
    private let alias: String?
    private var lines: [String] = []

    private init(alias: String?) {
        self.alias = alias
    }

    /// 7초 안에 끝난다. 끝나면 어느 큐에서든 completion을 한 번 부른다.
    static func run(alias: String? = nil, completion: @escaping @Sendable (String) -> Void) {
        let check = CellularCheck(alias: alias)
        check.monitor.start(queue: check.queue)
        // 첫 판단이 나올 틈을 준다.
        check.queue.asyncAfter(deadline: .now() + 0.5) { check.start(completion) }
    }

    private func start(_ completion: @escaping @Sendable (String) -> Void) {
        let path = monitor.currentPath
        monitor.cancel()
        let interfaces = CellularInterface.all(alias: alias)
        lines = [
            "\(ProcessInfo.processInfo.operatingSystemVersionString), \(Self.machine)",
            "시스템 판단: \(path.debugDescription), 이유 \(path.unsatisfiedReason)",
            "VPN: \(InterfaceAddress.vpnName() ?? "없음")",
            "셀룰러: " + (interfaces.isEmpty ? "없음" : interfaces.map(Self.describe).joined(separator: ", ")),
        ]

        var ways: [(name: String, apply: (NWParameters) -> Void)] = [
            ("시스템", { $0.requiredInterfaceType = .cellular }),
        ]
        for interface in interfaces where interface.hasRoute {
            guard let nwInterface = interface.nwInterface else {
                lines.append("\(interface.name): 쓸 수 없음")
                continue
            }
            ways.append((interface.name, { $0.requiredInterface = nwInterface }))
        }

        let group = DispatchGroup()
        var results = [String](repeating: "", count: ways.count * Self.targets.count)
        for (wayNumber, way) in ways.enumerated() {
            for (targetNumber, target) in Self.targets.enumerated() {
                let parameters = target.parameters()
                way.apply(parameters)
                parameters.preferNoProxies = true
                let connection = NWConnection(host: target.host, port: target.port, using: parameters)
                group.enter()
                Attempt(connection: connection, question: target.question).run(on: queue, limit: Self.limit) { result in
                    results[wayNumber * Self.targets.count + targetNumber] = "[\(way.name)] \(target.name): \(result)"
                    group.leave()
                }
            }
        }
        group.notify(queue: queue) { [self] in completion((lines + results).joined(separator: "\n")) }
    }

    private static func describe(_ interface: CellularInterface) -> String {
        let families = [interface.hasIPv4 ? "IPv4" : nil, interface.hasIPv6 ? "IPv6" : nil].compactMap { $0 }
        return interface.name + "(" + (families.isEmpty ? "길 없음" : families.joined(separator: "+")) + ")"
    }

    /// iPhone15,2 같은 기종 이름.
    private static var machine: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}

/// 연결 하나를 해 본다. 끝날 때까지 스스로를 붙들고 있다.
private final class Attempt: @unchecked Sendable {
    private let connection: NWConnection
    private let question: Data?
    private let started = DispatchTime.now()
    private var note = "답 없음"
    private var onEnd: ((String) -> Void)?

    init(connection: NWConnection, question: Data?) {
        self.connection = connection
        self.question = question
    }

    func run(on queue: DispatchQueue, limit: Double, onEnd: @escaping (String) -> Void) {
        self.onEnd = onEnd
        connection.stateUpdateHandler = { state in self.didChange(to: state) }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + limit) { self.end("안 됨, \(self.note)") }
    }

    private func didChange(to state: NWConnection.State) {
        switch state {
        case .waiting(let error):
            // 나아질 수도 있으니 제한 시간까지 기다린다.
            note = "기다림: \(error) \(connection.currentPath?.debugDescription ?? "")"
        case .failed(let error):
            end("안 됨, \(error)")
        case .ready:
            guard let question else { return succeed() }
            note = "연결은 됐지만 답 없음"
            connection.send(content: question, completion: .contentProcessed { _ in })
            connection.receive(minimumIncompleteLength: 12, maximumLength: 2048) { data, _, _, error in
                if data != nil { self.succeed() } else { self.end("안 됨, 답 대신 \(error.map { "\($0)" } ?? "끊김")") }
            }
        default:
            break
        }
    }

    private func succeed() {
        end("됨 \((DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000)ms")
    }

    private func end(_ result: String) {
        guard let onEnd else { return }
        self.onEnd = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        onEnd(result)
    }
}
