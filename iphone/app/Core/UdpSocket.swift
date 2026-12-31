import Darwin
import Foundation

/// 한 인터페이스로만 나가는 IPv4 UDP 소켓. 상대가 여럿이어도 늘 같은 포트로 주고받는다.
///
/// NWConnection은 상대마다 따로 열어야 하고, 포트를 정해 주어도 iOS가 조용히 다른 포트를 쓸 수 있다.
/// 큐에서만 쓴다.
final class UdpSocket {
    enum Outcome {
        case sent
        /// 보내지 못했지만 UDP에서는 흔한 일이다.
        case lost
        /// 이 소켓으로는 거기에 갈 수 없다.
        case unreachable
    }

    private static let largestDatagram = 65535
    /// 한 번 깨어나서 읽는 데이터그램 수. 다른 연결도 차례를 얻게 한다.
    private static let batch = 64

    private let descriptor: Int32
    private let source: DispatchSourceRead
    private var isPaused = false
    private var isClosed = false

    /// 인터페이스에 묶지 못하면 nil이다. 다른 길로 새지 않게 묶지 않은 소켓은 쓰지 않는다.
    init?(interface: Int, queue: DispatchQueue) {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return nil }
        var index = UInt32(interface)
        var size = Int32(Self.largestDatagram) // 기본값으로는 9KB가 넘는 데이터그램을 보낼 수 없다.
        var on: Int32 = 1 // 앱이 멈춘 동안 시스템이 거둬 간 소켓에 보내면 SIGPIPE로 앱이 죽는다.
        guard index != 0,
              setsockopt(descriptor, Int32(IPPROTO_IP), IP_BOUND_IF, &index, socklen_t(MemoryLayout.size(ofValue: index))) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout.size(ofValue: size))) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout.size(ofValue: on))) == 0,
              fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0
        else {
            Darwin.close(descriptor)
            return nil
        }
        self.descriptor = descriptor
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setCancelHandler { Darwin.close(descriptor) }
    }

    /// 닫지 않고 놓으면 멈춰 둔 DispatchSource 때문에 앱이 죽는다.
    deinit {
        close()
    }

    /// 소켓이 더는 쓸 수 없게 되면 onFailure를 부른다.
    func receive(_ onDatagram: @escaping (Destination, Data) -> Void, onFailure: @escaping () -> Void) {
        source.setEventHandler { [weak self] in
            for _ in 0..<Self.batch {
                guard let self, !self.isClosed, !self.isPaused else { return }
                switch self.next() {
                case .datagram(let sender, let payload): onDatagram(sender, payload)
                case .nothing: return
                case .failure: return onFailure()
                }
            }
        }
        source.activate()
    }

    func send(_ payload: Data, to address: [UInt8], port: UInt16) -> Outcome {
        guard !isClosed else { return .unreachable }
        var remote = sockaddr_in()
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = port.bigEndian
        withUnsafeMutableBytes(of: &remote.sin_addr) { $0.copyBytes(from: address) }
        let sent = payload.withUnsafeBytes { payload in
            withUnsafePointer(to: &remote) { remote in
                remote.withMemoryRebound(to: sockaddr.self, capacity: 1) { remote in
                    sendto(descriptor, payload.baseAddress, payload.count, 0, remote, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        if sent >= 0 { return .sent }
        switch errno {
        case EWOULDBLOCK, ENOBUFS, EINTR, EMSGSIZE, ECONNREFUSED: return .lost
        default: return .unreachable
        }
    }

    /// 읽지 않는 동안 넘치는 데이터그램은 시스템이 버린다.
    func pause() {
        guard !isPaused, !isClosed else { return }
        isPaused = true
        source.suspend()
    }

    func resume() {
        guard isPaused, !isClosed else { return }
        isPaused = false
        source.resume()
    }

    func close() {
        guard !isClosed else { return }
        resume()
        isClosed = true
        source.activate() // 읽기를 시작하기 전이었으면 이래야 취소가 끝난다.
        source.cancel()
    }

    private enum Received {
        case datagram(Destination, Data)
        case nothing
        case failure
    }

    private func next() -> Received {
        var sender = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        var result = 0
        let payload = [UInt8](unsafeUninitializedCapacity: Self.largestDatagram) { buffer, count in
            result = withUnsafeMutablePointer(to: &sender) { sender in
                sender.withMemoryRebound(to: sockaddr.self, capacity: 1) { sender in
                    recvfrom(descriptor, buffer.baseAddress, buffer.count, 0, sender, &length)
                }
            }
            count = max(0, result)
        }
        if result < 0 {
            switch errno {
            case EWOULDBLOCK, EINTR, ECONNREFUSED: return .nothing
            default: return .failure
            }
        }
        // 앱이 멈춘 동안 시스템이 거둬 간 소켓은 보낸 이도 없이 0바이트를 끝없이 준다.
        guard length > 0 else { return .failure }
        let address = withUnsafeBytes(of: sender.sin_addr) { Array($0) }
        return .datagram(Destination(host: .ipv4(address), port: UInt16(bigEndian: sender.sin_port)), Data(payload))
    }
}

/// 인터페이스에 묶은 UDP 소켓으로 DNS를 물어 답이 오는지 본다. 결과는 큐에서 한 번 알린다.
final class UdpTrial: @unchecked Sendable {
    private static let servers: [[UInt8]] = [[8, 8, 8, 8], [1, 1, 1, 1]]
    /// 데이터그램은 사라질 수 있어서 여러 번 보낸다.
    private static let rounds = 4

    private let socket: UdpSocket?
    private let queue: DispatchQueue
    private var onEnd: ((Bool) -> Void)?

    init(interface: Int, queue: DispatchQueue, onEnd: @escaping (Bool) -> Void) {
        self.queue = queue
        self.onEnd = onEnd
        socket = UdpSocket(interface: interface, queue: queue)
        socket?.receive({ [weak self] sender, _ in
            guard case .ipv4(let address) = sender.host, Self.servers.contains(address) else { return }
            self?.end(true)
        }, onFailure: { [weak self] in self?.end(false) })
        ask(Self.rounds)
    }

    /// 결과를 알리지 않고 그만둔다.
    func cancel() {
        onEnd = nil
        socket?.close()
    }

    private func ask(_ rounds: Int) {
        guard onEnd != nil else { return }
        guard rounds > 0, let socket else {
            // 부른 쪽이 이 객체를 붙든 다음에 알린다.
            return queue.async { self.end(false) }
        }
        for server in Self.servers { _ = socket.send(CellularCheck.query, to: server, port: 53) }
        queue.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.ask(rounds - 1) }
    }

    private func end(_ isWorking: Bool) {
        guard let onEnd else { return }
        cancel()
        onEnd(isWorking)
    }
}
