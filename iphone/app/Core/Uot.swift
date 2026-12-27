import Foundation

struct Datagram: Equatable {
    var remote: Destination
    var payload: Data
}

/// sing-box의 "UDP over TCP v2" 스트림 하나를 풀고 묶는다.
struct UotCodec {
    /// 이 이름으로 온 CONNECT는 진짜 접속이 아니라 UDP 스트림이다.
    static let magicName = "sp.v2.udp-over-tcp.arpa"

    private enum Mode {
        case unknown
        case anyRemote
        case fixedRemote(Destination)
    }

    private var mode = Mode.unknown
    private var input = ByteBuffer()

    /// 잘못된 주소가 오면 던진다. 그 뒤로는 프레임 경계를 알 수 없으므로 스트림을 닫아야 한다.
    mutating func decode(_ data: Data) throws -> [Datagram] {
        input.append(data)
        if case .unknown = mode {
            guard let header = try input.attempt(Self.readHeader) else { return [] }
            mode = header
        }
        var datagrams: [Datagram] = []
        while let datagram = try nextDatagram() {
            datagrams.append(datagram)
        }
        return datagrams
    }

    /// 상대를 하나로 정한 스트림은 프레임에 주소가 없으므로 다른 곳에서 온 데이터그램을 넘기면 안 된다.
    func accepts(from sender: Destination) -> Bool {
        guard case .fixedRemote(let remote) = mode else { return true }
        return remote.port == sender.port && remote.host.normalized == sender.host.normalized
    }

    func encode(_ datagram: Datagram) -> Data {
        var frame = Data()
        if case .anyRemote = mode {
            frame = AddressFormat.uotFrame.encode(datagram.remote)
        }
        frame.appendUInt16(UInt16(datagram.payload.count))
        frame.append(datagram.payload)
        return frame
    }

    private static func readHeader(from input: inout ByteBuffer) throws -> Mode? {
        guard let isConnect = input.readByte(),
              let remote = try AddressFormat.socks.read(from: &input)
        else { return nil }
        return isConnect == 0 ? .anyRemote : .fixedRemote(remote)
    }

    private mutating func nextDatagram() throws -> Datagram? {
        let mode = mode
        return try input.attempt { input in
            let remote: Destination
            if case .fixedRemote(let destination) = mode {
                remote = destination
            } else if let destination = try AddressFormat.uotFrame.read(from: &input) {
                remote = destination
            } else {
                return nil
            }
            guard let length = input.readUInt16(), let payload = input.readBytes(Int(length)) else { return nil }
            return Datagram(remote: remote, payload: Data(payload))
        }
    }
}
