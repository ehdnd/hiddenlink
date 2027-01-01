import Foundation
import Network

/// 목적지 하나에 TCP로 잇는다. 첫 길이 막힌 듯하면 나머지도 함께 해 보고, 먼저 이어진 것을 쓴다.
/// 큐에서만 쓴다.
final class Dialer: @unchecked Sendable {
    enum Outcome {
        case connected(NWConnection)
        case failed(SocksReply)
    }

    private static let patience = 1.0

    private let egress: Egress
    private let queue: DispatchQueue
    private let onEnd: (Outcome) -> Void
    private var routes: [Egress.Route]
    private var attempts: [NWConnection] = []
    private var isOver = false

    /// 허용하지 않는 목적지면 nil.
    init?(to destination: Destination, through egress: Egress, queue: DispatchQueue, onEnd: @escaping (Outcome) -> Void) {
        routes = egress.routes(to: destination)
        guard !routes.isEmpty else { return nil }
        self.egress = egress
        self.queue = queue
        self.onEnd = onEnd
    }

    func start() {
        let first = routes.removeFirst()
        // 직접 바꾼 주소에는 iOS가 길이 있다고 하므로, 대역이 틀렸어도 알려 주지 않는다.
        if first.method.nat64 != nil { tryOthersSoon() }
        attempt(first)
    }

    func cancel() {
        isOver = true
        attempts.forEach(drop)
    }

    private func attempt(_ route: Egress.Route) {
        let connection = egress.tcpConnection(by: route)
        attempts.append(connection)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            if let connection { self?.didChange(connection, by: route, to: state) }
        }
        connection.start(queue: queue)
    }

    private func drop(_ connection: NWConnection) {
        attempts.removeAll { $0 === connection }
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func didChange(_ connection: NWConnection, by route: Egress.Route, to state: NWConnection.State) {
        guard !isOver else { return }
        switch state {
        case .ready:
            egress.didConnect(connection, by: route)
            attempts.removeAll { $0 === connection }
            end(.connected(connection))
        case .waiting(let error) where egress.mayRecover(connection, by: route, from: error):
            tryOthersSoon()
        case .waiting(let error), .failed(let error):
            // 거절이나 경로 없음은 .failed가 아니라 .waiting으로 온다. 나아지기를 기다리지 않는다.
            let reply = Egress.reply(for: error, on: connection.currentPath)
            guard !egress.didFail(by: route, with: error) else { return end(.failed(reply)) }
            drop(connection)
            tryOthers()
            if attempts.isEmpty { end(.failed(reply)) }
        default:
            break
        }
    }

    private func tryOthers() {
        let others = routes
        routes = []
        others.forEach(attempt)
    }

    private func tryOthersSoon() {
        queue.asyncAfter(deadline: .now() + Self.patience) { [weak self] in
            guard let self, !self.isOver else { return }
            self.tryOthers()
        }
    }

    private func end(_ outcome: Outcome) {
        cancel()
        onEnd(outcome)
    }
}
