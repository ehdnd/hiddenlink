import Foundation

/// 탭이 시키는 대로 보내고 받는 쪽. 어떤 길로 이어졌든 같은 규칙을 쓴다.
///
///     E 바이트 하나      그 바이트를 그대로 돌려보낸다.
///     D 길이(4바이트)    정해진 무늬를 그만큼 보낸다.
///     U 길이(4바이트)    뒤따르는 무늬를 받아 보고 K와 처음 틀린 자리(4바이트)를 보낸다. 틀린 곳이 없으면 ffffffff다.
///     J 길이(4바이트)    뒤따르는 JSON은 여기서 할 수 없는 일이다. orders에 넣어 두고, 다 하면 reply로 같은 꼴의 답을 보낸다.
struct LabResponder {
    /// 한 번에 시킬 수 있는 최대 길이. 이보다 크면 잘못 온 것으로 본다.
    static let limit = 64 << 20

    private(set) var isBroken = false
    private(set) var received = 0
    var orders: [Data] = []
    private(set) var sent = 0

    private var command: [UInt8] = []
    private var expected = 0
    private var position = 0
    private var firstWrong: Int?
    private var order: Data?  // 받는 중인 JSON
    private var replies: [UInt8] = []
    private var pattern = 0..<0

    static func patternByte(at index: Int) -> UInt8 {
        UInt8(truncatingIfNeeded: index &* 31 &+ index >> 8)
    }

    mutating func feed(_ data: Data) {
        received += data.count
        for byte in data where !isBroken {
            if order != nil {
                order?.append(byte)
                position += 1
                if position == expected { finishOrder() }
            } else if position < expected {
                if byte != Self.patternByte(at: position), firstWrong == nil { firstWrong = position }
                position += 1
                if position == expected { finishUpload() }
            } else {
                command.append(byte)
                perform()
            }
        }
    }

    mutating func reply(_ json: Data) {
        replies.append(UInt8(ascii: "J"))
        replies.append(contentsOf: Self.bytes(of: UInt32(json.count)))
        replies.append(contentsOf: json)
    }

    /// 다음에 보낼 것. 없으면 nil이다.
    mutating func next(atMost count: Int) -> Data? {
        let data: Data
        if !replies.isEmpty {
            data = Data(replies.prefix(count))
            replies.removeFirst(data.count)
        } else if !pattern.isEmpty {
            let part = pattern.prefix(count)
            data = Data(part.map(Self.patternByte))
            pattern = part.upperBound..<pattern.upperBound
        } else {
            return nil
        }
        sent += data.count
        return data
    }

    private mutating func perform() {
        switch command[0] {
        case UInt8(ascii: "E"):
            guard command.count == 2 else { return }
            replies.append(command[1])
        case UInt8(ascii: "D"), UInt8(ascii: "U"), UInt8(ascii: "J"):
            guard command.count == 5 else { return }
            let length = command[1...].reduce(0) { $0 << 8 | Int($1) }
            guard length <= Self.limit, pattern.isEmpty else {
                isBroken = true
                return
            }
            if command[0] == UInt8(ascii: "D") {
                pattern = 0..<length
            } else if command[0] == UInt8(ascii: "J") {
                (order, expected, position) = (Data(), length, 0)
                if length == 0 { finishOrder() }
            } else {
                expected = length
                position = 0
                firstWrong = nil
                if length == 0 { finishUpload() }
            }
        default:
            isBroken = true
        }
        command = []
    }

    private mutating func finishUpload() {
        replies.append(UInt8(ascii: "K"))
        replies.append(contentsOf: Self.bytes(of: UInt32(truncatingIfNeeded: firstWrong ?? -1)))
        expected = 0
        position = 0
    }

    private mutating func finishOrder() {
        orders.append(order ?? Data())
        (order, expected, position) = (nil, 0, 0)
    }

    private static func bytes(of number: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: number >> (24 - 8 * $0)) }
    }
}
