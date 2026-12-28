import Foundation

/// SOCKS5 명령 0x81로 연 연결이 성공 응답 뒤에 주고받는 꼴. 길이 4바이트(빅 엔디언)와 내용을 되풀이하고, 길이 0이 그 방향의 끝이다.
///
/// USB 케이블로 iPhone의 포트에 들어오는 길(usbmux)은 연결이 통째로 끊긴 것만 전하고, 한쪽이 다 보냈다는 것(FIN)은 전하지 못한다.
/// 그래서 끝을 내용 사이에 적는다. 끝이 오기 전에 연결이 끊기면 전송이 깨진 것이다.
struct FrameCodec {
    enum ReadError: Error {
        case tooLong
        case dataAfterEnd
    }

    static let maximumLength = 65536

    /// 길이 0을 읽었다.
    private(set) var hasEnded = false
    private var header: [UInt8] = []
    /// 지금 읽는 프레임에서 아직 오지 않은 바이트 수.
    private var missing = 0

    /// 내용만 모아 돌려준다. 프레임이 다 오기를 기다리지 않고 온 만큼 준다.
    mutating func decode(_ data: Data) throws -> Data {
        var payload = Data()
        var rest = data[...]
        while let byte = rest.first {
            guard !hasEnded else { throw ReadError.dataAfterEnd }
            if missing > 0 {
                let part = rest.prefix(missing)
                payload.append(part)
                missing -= part.count
                rest = rest.dropFirst(part.count)
                continue
            }
            header.append(byte)
            rest = rest.dropFirst()
            guard header.count == 4 else { continue }
            missing = header.reduce(0) { $0 << 8 | Int($1) }
            header = []
            guard missing <= Self.maximumLength else { throw ReadError.tooLong }
            hasEnded = missing == 0
        }
        return payload
    }

    static func encode(_ data: Data, isLast: Bool) -> Data {
        var frames = Data(capacity: data.count + 8)
        var rest = data[...]
        while !rest.isEmpty {
            let part = rest.prefix(maximumLength)
            frames.appendUInt32(UInt32(part.count))
            frames.append(part)
            rest = rest.dropFirst(part.count)
        }
        if isLast { frames.appendUInt32(0) }
        return frames
    }
}
