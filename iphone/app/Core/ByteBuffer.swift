import Foundation

/// 아무렇게나 잘려 들어오는 스트림을 모아 앞에서부터 읽는 버퍼.
struct ByteBuffer {
    private var storage: [UInt8] = []
    private var head = 0

    var count: Int { storage.count - head }

    mutating func append(_ data: Data) {
        storage.removeFirst(head)
        head = 0
        storage.append(contentsOf: data)
    }

    /// 바이트가 모자라 body가 nil을 돌려주면 읽기 전 위치로 되돌린다.
    mutating func attempt<T>(_ body: (inout ByteBuffer) throws -> T?) rethrows -> T? {
        let start = head
        let result = try body(&self)
        if result == nil { head = start }
        return result
    }

    mutating func readBytes(_ length: Int) -> ArraySlice<UInt8>? {
        guard count >= length else { return nil }
        defer { head += length }
        return storage[head..<(head + length)]
    }

    mutating func readByte() -> UInt8? {
        readBytes(1)?.first
    }

    mutating func readUInt16() -> UInt16? {
        readBytes(2).map { $0.reduce(0) { $0 << 8 | UInt16($1) } }
    }

    mutating func readAll() -> Data {
        Data(readBytes(count) ?? [])
    }
}

extension Data {
    mutating func appendUInt16(_ value: UInt16) {
        append(UInt8(value >> 8))
        append(UInt8(value & 0xff))
    }

    mutating func appendUInt32(_ value: UInt32) {
        appendUInt16(UInt16(value >> 16))
        appendUInt16(UInt16(value & 0xffff))
    }
}

/// `ATYP 주소 포트` 표기. SOCKS5와 UoT 프레임은 종류 번호만 다르다.
struct AddressFormat {
    let ipv4: UInt8
    let ipv6: UInt8
    let name: UInt8

    static let socks = AddressFormat(ipv4: 1, ipv6: 4, name: 3)
    static let uotFrame = AddressFormat(ipv4: 0, ipv6: 1, name: 2)

    enum ReadError: Error {
        case unknownType
        case invalidName
    }

    /// 아직 다 들어오지 않았으면 nil.
    func read(from buffer: inout ByteBuffer) throws -> Destination? {
        guard let type = buffer.readByte() else { return nil }
        let host: Destination.Host
        switch type {
        case ipv4:
            guard let bytes = buffer.readBytes(4) else { return nil }
            host = .ipv4(Array(bytes))
        case ipv6:
            guard let bytes = buffer.readBytes(16) else { return nil }
            host = .ipv6(Array(bytes))
        case name:
            guard let length = buffer.readByte(), let bytes = buffer.readBytes(Int(length)) else { return nil }
            guard let text = String(bytes: bytes, encoding: .utf8), !text.isEmpty, !text.contains("\0") else {
                throw ReadError.invalidName
            }
            host = .name(text)
        default:
            throw ReadError.unknownType
        }
        guard let port = buffer.readUInt16() else { return nil }
        return Destination(host: host, port: port)
    }

    func encode(_ destination: Destination) -> Data {
        var data = Data()
        switch destination.host {
        case .ipv4(let bytes):
            data.append(ipv4)
            data.append(contentsOf: bytes)
        case .ipv6(let bytes):
            data.append(ipv6)
            data.append(contentsOf: bytes)
        case .name(let text):
            data.append(name)
            data.append(UInt8(text.utf8.count))
            data.append(contentsOf: text.utf8)
        }
        data.appendUInt16(destination.port)
        return data
    }
}
