import Foundation
import Network

/// UoT 스트림 하나, 곧 탭 앱의 UDP 소켓 하나. 목적지마다 NWConnection을 하나씩 쓴다.
final class UdpRelay: @unchecked Sendable {
    private final class Flow: @unchecked Sendable {
        let connection: NWConnection
        var lastUsed = ContinuousClock.now
        var unsentBytes = 0
        var isPaused = false
        /// 포트를 정해서 열었고 아직 열리지 않았으면, 다른 포트로 다시 보낼 수 있게 보낸 것을 들고 있다.
        var early: [Data]?

        init(connection: NWConnection, isPinned: Bool) {
            self.connection = connection
            early = isPinned ? [] : nil
        }
    }

    private static let maximumFlows = 128
    private static let flowIdleLimit = Duration.seconds(60)
    private static let streamIdleLimit = Duration.seconds(120)
    private static let bufferLimit = 256 * 1024

    private let client: NWConnection
    private let egress: Egress
    private let traffic: Traffic
    private let queue: DispatchQueue
    private let onEnd: () -> Void

    /// 목적지가 달라도 같은 포트로 나간다. 그래야 상대끼리 직접 잇는 통화와 게임이 된다.
    /// 이 포트로 나갈 수 없으면 nil로 바꾸고 포트를 시스템에 맡긴다.
    private var localPort = NWEndpoint.Port(rawValue: .random(in: 49152...65535))
    private var codec = UotCodec()
    private var flows: [Destination: Flow] = [:]
    private var lastDatagram = ContinuousClock.now
    private var unsentToClient = 0
    private var isStopped = false

    init(client: NWConnection, egress: Egress, traffic: Traffic, queue: DispatchQueue, onEnd: @escaping () -> Void) {
        self.client = client
        self.egress = egress
        self.traffic = traffic
        self.queue = queue
        self.onEnd = onEnd
    }

    func start(with early: Data) {
        handle(early)
        readClient()
    }

    func stop() {
        isStopped = true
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
        guard let flow = flows[datagram.remote] ?? openFlow(to: datagram.remote),
              flow.unsentBytes < Self.bufferLimit else { return }
        let count = datagram.payload.count
        flow.lastUsed = lastDatagram
        flow.unsentBytes += count
        flow.early?.append(datagram.payload)
        flow.connection.send(content: datagram.payload, completion: .contentProcessed { [weak self, weak flow] error in
            flow?.unsentBytes -= count
            if error == nil { self?.traffic.count(count, .up) }
        })
    }

    private func openFlow(to remote: Destination) -> Flow? {
        guard let connection = egress.udpConnection(to: remote, from: localPort) else { return nil }
        if flows.count >= Self.maximumFlows,
           let oldest = flows.min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
            drop(oldest.key)
        }
        let flow = Flow(connection: connection, isPinned: localPort != nil)
        flows[remote] = flow
        connection.stateUpdateHandler = { [weak self, weak flow] state in
            guard let self, let flow, self.flows[remote] === flow else { return }
            switch state {
            case .ready:
                flow.early = nil
            case .waiting where flow.connection.isWakingCellular:
                break
            case .waiting, .failed:
                self.drop(remote)
                guard let early = flow.early else { break }
                self.localPort = nil
                early.forEach { self.send(Datagram(remote: remote, payload: $0)) }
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
            self.traffic.count(datagram.payload.count, .down)
            guard self.unsentToClient < Self.bufferLimit else { return }
            for (remote, flow) in self.flows where flow.isPaused {
                flow.isPaused = false
                self.receive(from: remote, on: flow)
            }
        })
    }
}
