import Foundation
import Network
#if os(iOS)
import CoreTelephony
#endif

/// 셀룰러로 정말 나갈 수 있는지 여러 길과 상대로 해 보고 글로 정리한다. 주소와 연결 코드는 적지 않는다.
final class CellularCheck: @unchecked Sendable {
    /// 통한 방법.
    struct Finding {
        /// 어떤 상대까지 통했는지.
        enum Reach {
            /// IPv4 주소. iOS가 주소를 바꾸어 준 것도 여기에 든다.
            case ipv4
            /// IPv4 주소를 앱이 바꾸어야만 통했다.
            case translated
            /// 이름만. 나은 것이 없을 때만 쓴다.
            case name
        }

        var way: CellularWay
        var reach: Reach
        /// 그때 IPv4 주소를 바꾼 대역.
        var nat64: Nat64?

        /// 탭이 인터넷을 쓸 수 있는지. 탭은 IPv4 주소로만 나간다.
        var servesTablet: Bool { reach != .name }
    }

    private struct Target {
        var name: String
        var host: NWEndpoint.Host
        var port: NWEndpoint.Port
        var makeParameters: () -> NWParameters
        /// 연결된 뒤 보낼 것. 답이 와야 된 것으로 본다. 없으면 연결만 본다.
        var question: Data?
        /// 답하면 무엇이 통한 것인지. nil이면 답해도 인터넷이 된다고 보지 않는다.
        var reach: Finding.Reach?
        /// IPv4 주소를 앱이 바꾼 대역.
        var nat64: Nat64?

        func connection(by way: CellularWay) -> NWConnection {
            let parameters = makeParameters()
            way.apply(to: parameters)
            parameters.preferNoProxies = true
            return NWConnection(host: host, port: port, using: parameters)
        }
    }

    /// captive.apple.com의 A 레코드를 묻는 DNS 질의.
    static let query: Data = {
        var query = Data([0x48, 0x4c, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0])
        for label in ["captive", "apple", "com"] {
            query.append(UInt8(label.utf8.count))
            query.append(contentsOf: label.utf8)
        }
        query.append(contentsOf: [0, 0, 1, 0, 1])
        return query
    }()

    private static let framedQuery = Data([0, UInt8(query.count)]) + query

    /// 앞의 둘은 탭이 인터넷이 되는지 볼 때 쓰는 상대다. 그것은 안 되고 그다음 것만 되면 iOS가 통신사의 주소 변환 대역을 모르는 것이다.
    private static func targets(_ nat64: Nat64) -> [Target] {
        [
            Target(name: "DNS 1.1.1.1", host: "1.1.1.1", port: 53, makeParameters: { .tcp }, question: framedQuery, reach: .ipv4),
            Target(name: "DNS 8.8.8.8", host: "8.8.8.8", port: 53, makeParameters: { .tcp }, question: framedQuery, reach: .ipv4),
        ] + nat64.guesses.map {
            Target(name: "DNS 8.8.8.8(앱이 IPv6로 바꿈)", host: $0.host(for: [8, 8, 8, 8]), port: 53, makeParameters: { .tcp }, question: framedQuery, reach: .translated, nat64: $0)
        } + [
            Target(name: "DNS 1.1.1.1 UDP", host: "1.1.1.1", port: 53, makeParameters: { .udp }, question: query),
            Target(name: "DNS 8.8.8.8 UDP", host: "8.8.8.8", port: 53, makeParameters: { .udp }, question: query),
            Target(name: "1.1.1.1:443", host: "1.1.1.1", port: 443, makeParameters: { .tcp }),
            Target(name: "captive.apple.com:80", host: "captive.apple.com", port: 80, makeParameters: { .tcp }, question: Data("GET / HTTP/1.0\r\nHost: captive.apple.com\r\n\r\n".utf8), reach: .name),
        ]
    }
    private static let limit = 6.0
    private static let patience = 0.3

    private let queue = DispatchQueue(label: "app.hiddenlink.check", qos: .userInitiated)
    private let monitor = NWPathMonitor(requiredInterfaceType: .cellular)
    private let alias: String?
    private var lines: [String] = []
    #if os(iOS)
    private let permission = CTCellularData()
    #endif

    private init(alias: String?) {
        self.alias = alias
        #if os(iOS)
        permission.cellularDataRestrictionDidUpdateNotifier = { _ in }  // 이것이 있어야 상태를 알려 준다.
        #endif
    }

    /// 방법마다 정말 답이 오는지 보고, 답한 방법을 큐에서 한 번 넘긴다. 앞의 방법에 1초씩 먼저 기회를 준다.
    /// 아무도 답하지 않으면 nil이다.
    static func firstWorking(of ways: [CellularWay], nat64: Nat64, on queue: DispatchQueue,
                             completion: @escaping (Finding?) -> Void) {
        var attempts: [Attempt] = []
        var unanswered = 0
        var isOver = false
        var spare: Finding?
        func finish(with finding: Finding?) {
            guard !isOver else { return }
            isOver = true
            attempts.forEach { $0.cancel() }
            completion(finding)
        }
        for (number, way) in ways.enumerated() {
            for target in targets(nat64) {
                guard let reach = target.reach else { continue }
                let attempt = Attempt(target.connection(by: way), question: target.question)
                attempts.append(attempt)
                unanswered += 1
                queue.asyncAfter(deadline: .now() + Double(number)) {
                    guard !isOver else { return }
                    attempt.run(on: queue, limit: limit) { (_: String, isWorking: Bool) in
                        unanswered -= 1
                        let finding = isWorking ? Finding(way: way, reach: reach, nat64: attempt.nat64 ?? target.nat64) : nil
                        switch finding?.reach {
                        case .ipv4:
                            finish(with: finding)
                        case .translated where spare?.reach != .translated:
                            // iOS가 바꾸어 주면 그편이 나으니 조금 더 기다려 본다.
                            spare = finding
                            queue.asyncAfter(deadline: .now() + patience) { finish(with: finding) }
                        case .name:
                            spare = spare ?? finding
                        default:
                            break
                        }
                        if unanswered == 0 { finish(with: spare) }
                    }
                }
            }
        }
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
            "Wi-Fi: \(LinkAddress.current(through: [.wifi]) == nil ? "연결 안 됨" : "연결됨")",
            "VPN: \(InterfaceAddress.vpnName() ?? "없음")",
            "셀룰러: " + (interfaces.isEmpty ? "없음" : interfaces.map(Self.describe).joined(separator: ", ")),
        ]

        var ways = [CellularWay.system]
        for interface in interfaces where interface.hasRoute {
            guard let nwInterface = interface.nwInterface else {
                lines.append("\(interface.name): 쓸 수 없음")
                continue
            }
            ways.append(.found(nwInterface))
        }

        let group = DispatchGroup()
        let targets = Self.targets(.wellKnown)
        var results = [String](repeating: "", count: ways.count * targets.count)
        for (wayNumber, way) in ways.enumerated() {
            for (targetNumber, target) in targets.enumerated() {
                group.enter()
                Attempt(target.connection(by: way), question: target.question).run(on: queue, limit: Self.limit) { result, _ in
                    results[wayNumber * targets.count + targetNumber] = "[\(way.interface?.name ?? "시스템")] \(target.name): \(result)"
                    group.leave()
                }
            }
        }
        // 통화와 게임에 쓰는 소켓이 통하는지도 본다.
        var trials: [UdpTrial] = []
        for interface in interfaces where interface.hasIPv4 {
            group.enter()
            trials.append(UdpTrial(interface: interface.index, queue: queue) { isWorking in
                results.append("[\(interface.name)] UDP 소켓: \(isWorking ? "됨" : "안 됨")")
                group.leave()
            })
        }
        group.notify(queue: queue) { [self] in
            trials.removeAll()
            #if os(iOS)
            switch permission.restrictedState {
            case .restricted: lines.append("앱의 셀룰러 권한: 막힘")
            case .notRestricted: lines.append("앱의 셀룰러 권한: 허용")
            default: lines.append("앱의 셀룰러 권한: 모름")
            }
            #endif
            completion((lines + results).joined(separator: "\n"))
        }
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
    /// 한 번이라도 iOS가 길이 없다고 했는지. 그래도 이어질 수 있다.
    private var hasWaited = false
    private(set) var nat64: Nat64?
    private var onEnd: ((String, Bool) -> Void)?

    init(_ connection: NWConnection, question: Data?) {
        self.connection = connection
        self.question = question
    }

    func run(on queue: DispatchQueue, limit: Double, onEnd: @escaping (_ result: String, _ isWorking: Bool) -> Void) {
        self.onEnd = onEnd
        connection.stateUpdateHandler = { state in self.didChange(to: state) }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + limit) { self.end("안 됨, \(self.note)") }
    }

    private func didChange(to state: NWConnection.State) {
        switch state {
        case .waiting(let error):
            // 나아질 수도 있으니 제한 시간까지 기다린다.
            hasWaited = true
            note = "기다림: \(error) \(connection.currentPath?.debugDescription ?? "")"
        case .failed(let error):
            end("안 됨, \(error)")
        case .ready:
            guard let question else { return succeed() }
            if !hasWaited { note = "연결은 됐지만 답 없음" }
            connection.send(content: question, completion: .contentProcessed { _ in })
            connection.receive(minimumIncompleteLength: 12, maximumLength: 2048) { data, _, _, error in
                if data != nil { self.succeed() } else { self.end("안 됨, 답 대신 \(error.map { "\($0)" } ?? "끊김")") }
            }
        default:
            break
        }
    }

    private func succeed() {
        let time = (DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
        var detail = hasWaited ? ", 처음에는 \(note)" : ""
        nat64 = Nat64(learnedFrom: connection)
        // iOS는 주소를 바꾸기 전에 늘 길이 없다고 하므로 그 말은 쓸모가 없다.
        if let nat64 { detail = ", iOS가 IPv6로 바꿈(\(nat64 == .wellKnown ? "표준" : "통신사") 대역)" }
        end(isWorking: true, "됨 \(time)ms" + detail)
    }

    /// 결과를 알리지 않고 그만둔다.
    func cancel() {
        onEnd = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func end(isWorking: Bool = false, _ result: String) {
        guard let onEnd else { return }
        cancel()
        onEnd(result, isWorking)
    }
}
