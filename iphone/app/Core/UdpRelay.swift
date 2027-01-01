import Foundation
import Network

/// UoT 스트림 하나, 곧 탭 앱의 UDP 소켓 하나.
///
/// IPv4는 소켓 하나로 주고받는다. 상대가 달라도 같은 포트로 나가야 상대끼리 직접 잇는 통화와 게임이 된다.
/// 그럴 수 없는 목적지에는 NWConnection을 하나씩 쓴다. 이름을 찾고, IPv6만 있는 셀룰러에서 주소를 바꾸고, 잠든 셀룰러를 깨워 준다.
final class UdpRelay: @unchecked Sendable {
    private final class Flow: @unchecked Sendable {
        let connection: NWConnection
        var lastUsed = ContinuousClock.now
        var unsentBytes = 0
        var isPaused = false

        init(connection: NWConnection) {
            self.connection = connection
        }
    }

    private static let maximumFlows = 128
    private static let flowIdleLimit = Duration.seconds(60)
    private static let streamIdleLimit = Duration.seconds(120)
    private static let bufferLimit = 256 * 1024

    private let client: NWConnection
    private let egress: Egress
    private let count: (Int, Traffic.Direction) -> Void
    private let queue: DispatchQueue
    private let onEnd: () -> Void

    private var socket: UdpSocket?
    private var codec = UotCodec()
    private var flows: [Destination: Flow] = [:]
    private var lastDatagram = ContinuousClock.now
    private var unsentToClient = 0
    private var isStopped = false

    init(client: NWConnection, egress: Egress, queue: DispatchQueue,
         count: @escaping (Int, Traffic.Direction) -> Void, onEnd: @escaping () -> Void) {
        self.client = client
        self.egress = egress
        self.queue = queue
        self.count = count
        self.onEnd = onEnd
    }

    func start(with early: Data) {
        handle(early)
        readClient()
    }

    func stop() {
        isStopped = true
        socket?.close()
        flows.keys.forEach(drop)
    }

    func tick(_ now: ContinuousClock.Instant) {
        for (remote, flow) in flows where now - flow.lastUsed > Self.flowIdleLimit {
            drop(remote)
        }
        if now - lastDatagram > Self.streamIdleLimit { onEnd() }
    }

    // MARK: 탭 → 인터넷

    private func readClient() {
        guard !isStopped else { return }
        client.receive(minimumIncompleteLength: 1, maximumLength: SocksSession.chunkSize) { [weak self] data, _, isComplete, error in
            guard let self, !self.isStopped else { return }
            if let data { self.handle(data) }
            if isComplete || error != nil {
                self.onEnd()
            } else {
                self.readClient()
            }
        }
    }

    private func handle(_ data: Data) {
        do {
            for datagram in try codec.decode(data) { send(datagram) }
        } catch {
            onEnd()
        }
    }

    /// 보낼 수 없는 데이터그램은 UDP답게 조용히 버린다.
    private func send(_ datagram: Datagram) {
        lastDatagram = .now
        if flows[datagram.remote] == nil && sendFromSocket(datagram) { return }
        guard let flow = flows[datagram.remote] ?? openFlow(to: datagram.remote),
              flow.unsentBytes < Self.bufferLimit else { return }
        let size = datagram.payload.count
        flow.lastUsed = lastDatagram
        flow.unsentBytes += size
        flow.connection.send(content: datagram.payload, completion: .contentProcessed { [weak self, weak flow] error in
            flow?.unsentBytes -= size
            if error == nil { self?.count(size, .up) }
        })
    }

    /// 소켓으로 보낼 수 없는 목적지면 false.
    private func sendFromSocket(_ datagram: Datagram) -> Bool {
        guard egress.allows(datagram.remote), case .ipv4(let address) = datagram.remote.host.normalized,
              let socket = socket ?? openSocket()
        else { return false }
        switch socket.send(datagram.payload, to: address, port: datagram.remote.port) {
        case .sent: count(datagram.payload.count, .up)
        case .lost: break
        case .unreachable: return false
        }
        return true
    }

    private func openSocket() -> UdpSocket? {
        socket = egress.udpSocket(queue: queue)
        socket?.receive({ [weak self] sender, payload in
            guard let self, self.egress.allows(sender), self.codec.accepts(from: sender) else { return }
            self.deliver(Datagram(remote: sender, payload: payload))
            if self.unsentToClient >= Self.bufferLimit { self.socket?.pause() }
        }, onFailure: { [weak self] in
            self?.socket?.close()
            self?.socket = nil
        })
        return socket
    }

    private func openFlow(to remote: Destination) -> Flow? {
        guard let route = egress.routes(to: remote).first else { return nil }
        let connection = egress.udpConnection(by: route)
        if flows.count >= Self.maximumFlows,
           let oldest = flows.min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
            drop(oldest.key)
        }
        let flow = Flow(connection: connection)
        flows[remote] = flow
        connection.stateUpdateHandler = { [weak self, weak flow] state in
            guard let self, let flow, self.flows[remote] === flow else { return }
            switch state {
            case .waiting(let error) where self.egress.mayRecover(flow.connection, by: route, from: error):
                break
            case .waiting, .failed:
                self.drop(remote)
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive(from: remote, on: flow)
        return flow
    }

    private func drop(_ remote: Destination) {
        guard let flow = flows.removeValue(forKey: remote) else { return }
        flow.connection.stateUpdateHandler = nil
        flow.connection.cancel()
    }

    // MARK: 인터넷 → 탭

    private func receive(from remote: Destination, on flow: Flow) {
        flow.connection.receiveMessage { [weak self, weak flow] payload, context, _, error in
            guard let self, let flow, self.flows[remote] === flow else { return }
            let hasEnded = payload == nil && context?.isFinal == true
            guard error == nil, !hasEnded else { return self.drop(remote) }
            flow.lastUsed = .now
            self.deliver(Datagram(remote: remote, payload: payload ?? Data()))
            // 탭이 느리면 읽기를 멈춘다. 넘치는 데이터그램은 시스템 버퍼에서 버려진다.
            if self.unsentToClient < Self.bufferLimit {
                self.receive(from: remote, on: flow)
            } else {
                flow.isPaused = true
            }
        }
    }

    private func deliver(_ datagram: Datagram) {
        lastDatagram = .now
        let frame = codec.encode(datagram)
        unsentToClient += frame.count
        client.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self, !self.isStopped else { return }
            guard error == nil else { return self.onEnd() }
            self.unsentToClient -= frame.count
            self.count(datagram.payload.count, .down)
            guard self.unsentToClient < Self.bufferLimit else { return }
            self.socket?.resume()
            for (remote, flow) in self.flows where flow.isPaused {
                flow.isPaused = false
                self.receive(from: remote, on: flow)
            }
        })
    }
}
