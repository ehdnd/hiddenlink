import Foundation
import Network

protocol SocksSessionDelegate: AnyObject {
    func session(from peer: NWEndpoint, over way: TabletWay, tried code: [UInt8]) -> CodeGuard.Verdict
    func sessionDidEnd(_ session: SocksSession)
}

/// 탭이 쓰는 TCP 연결 하나. 모든 함수와 콜백은 서버 큐에서만 돈다.
final class SocksSession: @unchecked Sendable {
    private enum Phase {
        case opening, handshake, connecting, relaying, closing, ended
    }

    /// 한 번에 읽는 최대 바이트. 방향마다 이만큼까지만 앱 메모리에 머문다.
    static let chunkSize = 64 * 1024

    let way: TabletWay
    var isRelaying: Bool { phase == .relaying && openDirections > 0 }
    var isWaitingForCode: Bool { handshake.isWaitingForCode }

    private let client: NWConnection
    private let egress: Egress
    private let traffic: Traffic
    private let queue: DispatchQueue
    private weak var delegate: SocksSessionDelegate?

    private var phase = Phase.opening
    private var deadline: ContinuousClock.Instant?
    private var handshake: SocksHandshake
    private var clientHasFinished = false
    private var upstream: NWConnection?
    private var destination: Destination?
    /// 마지막 조각까지 넘긴 방향.
    private var finished: Set<Traffic.Direction> = []
    private var openDirections = 2
    /// 탭과 프레임으로 주고받을 때 탭이 보낸 것을 읽는다. 받은 그대로 넘기는 연결이면 nil.
    private var frames: FrameCodec?
    private var udpRelay: UdpRelay?

    init(client: NWConnection, way: TabletWay, egress: Egress, traffic: Traffic,
         queue: DispatchQueue, delegate: SocksSessionDelegate) {
        self.client = client
        self.way = way
        self.handshake = SocksHandshake(isTrusted: way == .airDrop) { [weak delegate] code in
            delegate?.session(from: client.endpoint, over: way, tried: code) ?? .refused
        }
        self.egress = egress
        self.traffic = traffic
        self.queue = queue
        self.delegate = delegate
    }

    func start() {
        watchClient()
        client.start(queue: queue)
    }

    /// 이미 이어져 있던 연결을 탭이 쓰기 시작했다. first는 탭이 보낸 첫 바이트다.
    func start(after first: Data, isComplete: Bool) {
        phase = .handshake
        watchClient()
        takeHandshake(first, isComplete: isComplete)
    }

    private func watchClient() {
        deadline = .now + .seconds(30)
        client.stateUpdateHandler = { [weak self] state in self?.clientDidChange(to: state) }
    }

    /// 전송이 깨졌으면 받던 쪽이 끝까지 받은 줄 알지 않게 RST로 끊는다.
    func end(broken: Bool = false) {
        guard phase != .ended else { return }
        phase = .ended
        udpRelay?.stop()
        for connection in [client, upstream] {
            connection?.stateUpdateHandler = nil
            if broken { connection?.forceCancel() } else { connection?.cancel() }
        }
        delegate?.sessionDidEnd(self)
    }

    /// 서버가 1초마다 부른다.
    func tick(_ now: ContinuousClock.Instant) {
        udpRelay?.tick(now)
        guard let deadline, now >= deadline else { return }
        if phase == .connecting {
            close(sending: SocksReply.timedOut.message)
        } else {
            end()
        }
    }

    private func clientDidChange(to state: NWConnection.State) {
        switch state {
        case .ready where phase == .opening:
            phase = .handshake
            readHandshake()
        case .failed where finished.contains(.down):
            endIfClosed()
        case .waiting, .failed, .cancelled:
            end(broken: phase == .connecting || phase == .relaying)
        default:
            break
        }
    }

    // MARK: 협상

    private func readHandshake() {
        client.receive(minimumIncompleteLength: 1, maximumLength: Self.chunkSize) { [weak self] data, _, isComplete, error in
            guard let self, self.phase == .handshake else { return }
            self.takeHandshake(data ?? Data(), isComplete: isComplete, isBroken: error != nil)
        }
    }

    private func takeHandshake(_ data: Data, isComplete: Bool, isBroken: Bool = false) {
        clientHasFinished = isComplete
        for action in handshake.feed(data) {
            perform(action)
        }
        guard phase == .handshake else { return }
        if isComplete || isBroken {
            end()
        } else {
            readHandshake()
        }
    }

    private func perform(_ action: SocksHandshake.Action) {
        switch action {
        case .send(let reply):
            send(reply)
        case .rejectCode(let reply):
            close(sending: reply, finishing: false)
        case .close(let reply):
            close(sending: reply)
        case .connect(let destination, let inFrames):
            if destination.host != .name(UotCodec.magicName) {
                if inFrames { frames = FrameCodec() }
                connect(to: destination)
            } else if inFrames {
                close(sending: SocksReply.badCommand.message)
            } else {
                startUdpRelay()
            }
        }
    }

    private func send(_ reply: Data) {
        client.send(content: reply, completion: .contentProcessed { _ in })
    }

    /// 마지막 응답을 보내고 1초 안에 닫는다. 남은 입력을 읽어 버려야 RST가 응답을 지우지 않는다.
    private func close(sending reply: Data, finishing: Bool = true) {
        guard !reply.isEmpty else { return end() }
        phase = .closing
        deadline = nil
        upstream?.stateUpdateHandler = nil
        upstream?.cancel()
        upstream = nil
        client.send(content: reply, contentContext: finishing ? .finalMessage : .defaultMessage,
                    isComplete: true, completion: .contentProcessed { _ in })
        if !clientHasFinished { discardInput() }
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.end() }
    }

    private func discardInput() {
        client.receive(minimumIncompleteLength: 1, maximumLength: Self.chunkSize) { [weak self] _, _, isComplete, error in
            guard let self, self.phase == .closing else { return }
            if isComplete || error != nil {
                self.end()
            } else {
                self.discardInput()
            }
        }
    }

    // MARK: TCP 중계

    private func connect(to destination: Destination) {
        guard let upstream = egress.tcpConnection(to: destination) else {
            return close(sending: SocksReply.notAllowed.message)
        }
        phase = .connecting
        deadline = .now + .seconds(10)
        self.upstream = upstream
        self.destination = destination
        upstream.stateUpdateHandler = { [weak self] state in self?.upstreamDidChange(to: state) }
        upstream.start(queue: queue)
    }

    private func upstreamDidChange(to state: NWConnection.State) {
        switch (phase, state) {
        case (.connecting, .ready):
            startRelay()
        case (.connecting, .waiting(let error)) where mayRecover(from: error):
            break  // 연결 제한 시간까지 기다린다.
        case (.connecting, .waiting(let error)), (.connecting, .failed(let error)):
            // 거절이나 경로 없음은 .failed가 아니라 .waiting으로 온다. 나아지기를 기다리지 않는다.
            close(sending: Egress.reply(for: error, on: upstream?.currentPath).message)
        case (.relaying, .failed) where finished.contains(.up):
            endIfClosed()
        case (.relaying, .failed):
            end(broken: true)
        default:
            break
        }
    }

    private func mayRecover(from error: NWError) -> Bool {
        guard let upstream, let destination else { return false }
        return egress.mayRecover(upstream, to: destination, from: error)
    }

    private func startRelay() {
        phase = .relaying
        deadline = nil
        send(SocksReply.succeeded.message)
        let early = handshake.takeRemainder()
        if early.isEmpty && !clientHasFinished {
            pump(.up)
        } else {
            relay(early, isComplete: clientHasFinished, .up)
        }
        if phase == .relaying { pump(.down) }
    }

    /// 한 방향 중계. 읽은 조각을 다 보낸 다음에야 더 읽으므로 느린 쪽에 맞춰 저절로 늦춰진다.
    private func pump(_ direction: Traffic.Direction) {
        let source = direction == .up ? client : upstream
        source?.receive(minimumIncompleteLength: 1, maximumLength: Self.chunkSize) { [weak self] data, _, isComplete, error in
            guard let self, self.phase == .relaying else { return }
            if data == nil && error != nil {
                self.end(broken: true)
            } else {
                self.relay(data, isComplete: isComplete, direction)
            }
        }
    }

    private func relay(_ data: Data?, isComplete: Bool, _ direction: Traffic.Direction) {
        guard direction == .up, frames != nil else { return forward(data, isLast: isComplete, direction) }
        guard let payload = try? frames?.decode(data ?? Data()), let hasEnded = frames?.hasEnded,
              !isComplete || hasEnded && finished.contains(.down) else { return end(broken: true) }
        guard hasEnded || !payload.isEmpty else { return pump(.up) }
        forward(payload, isLast: hasEnded, .up)
        if hasEnded && !isComplete { awaitDisconnect() }
    }

    /// 프레임으로 주고받는 탭은 다 보낸 뒤에도 연결을 열어 둔다. 이쪽이 끝을 보내기 전에 끊으면 받기를 그만둔 것이다.
    private func awaitDisconnect() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] data, _, _, _ in
            guard let self, self.phase == .relaying else { return }
            guard data?.isEmpty != false, self.finished.contains(.down) else { return self.end(broken: true) }
            self.clientHasFinished = true
            self.endIfClosed()
        }
    }

    private func forward(_ data: Data?, isLast: Bool, _ direction: Traffic.Direction) {
        let sink = direction == .up ? upstream : client
        let isFramed = direction == .down && frames != nil
        if isLast { finished.insert(direction) }
        // finalMessage를 끝내면 FIN이 나간다. 반대 방향은 그대로 열려 있다.
        sink?.send(content: isFramed ? FrameCodec.encode(data ?? Data(), isLast: isLast) : data,
                   contentContext: isLast && !isFramed ? .finalMessage : .defaultMessage,
                   isComplete: true, completion: .contentProcessed { [weak self] error in
            guard let self, self.phase == .relaying else { return }
            if error == nil { self.traffic.count(data?.count ?? 0, direction) }
            if isLast || error != nil {
                // 받는 쪽이 죽었다면 반대 방향의 읽기도 곧 실패하므로 거기서 세션이 끝난다.
                self.openDirections -= 1
                self.endIfClosed()
            } else {
                self.pump(direction)
            }
        })
    }

    /// 두 방향을 다 넘겼으면 상대들이 끝까지 받았는지 확인하고 닫는다.
    ///
    /// 한 연결의 두 방향이 모두 닫히면 .failed(ENETDOWN)가 온다. 이때 읽지 않은 데이터가 남아 있을 수 있어서
    /// pump가 마저 읽어 넘기기 전에는 세션을 끝내지 않는다.
    private func endIfClosed() {
        guard phase == .relaying, openDirections == 0 else { return }
        // TLS 위에서는 탭이 끊어도 .failed가 오지 않는다.
        let clientHasLeft = client.hasFailed || frames != nil && clientHasFinished
        if clientHasLeft && upstream?.hasFailed != false {
            end()
        } else if deadline == nil {
            deadline = .now + .seconds(5)
            // 프레임으로 끝을 알린 연결에는 아직 FIN을 보내지 않았다.
            // TLS 위에서는 이것이 전해지지 않아서, 탭이 끊지 않으면 5초 뒤에 이쪽이 끊는다.
            if frames != nil {
                client.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
            }
        }
    }

    // MARK: UDP 중계

    private func startUdpRelay() {
        phase = .relaying
        deadline = nil
        send(SocksReply.succeeded.message)
        let relay = UdpRelay(client: client, egress: egress, traffic: traffic, queue: queue) { [weak self] in
            self?.end()
        }
        udpRelay = relay
        relay.start(with: handshake.takeRemainder())
    }
}

private extension NWConnection {
    var hasFailed: Bool {
        if case .failed = state { return true }
        return false
    }
}
