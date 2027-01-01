import Foundation

/// 탭이 낸 코드가 맞는지 본다. 여섯 자리 숫자는 제한이 없으면 몇 분 만에 모두 대입해 볼 수 있어서,
/// 틀린 코드가 여러 가지 들어오면 한동안 처음 보는 기기의 코드는 보지 않는다. 틀린 줄 아는 코드에도 틀렸다고 하지 않는다.
/// 그러면 탭이 코드를 다시 물을 텐데, 맞는 것을 넣어도 소용이 없다.
///
/// 옛 코드를 되풀이하는 탭은 한 번으로 치고, 코드를 알던 기기는 막지 않는다.
struct CodeGuard {
    enum Verdict {
        case right
        case wrong
        /// 틀린 코드가 너무 많아 맞는지 보지 않았다.
        case refused
    }

    static let limit = 10
    static let memory = Duration.seconds(600)

    private let code: [UInt8]
    /// 마지막으로 낸 코드가 맞았던 기기의 주소.
    private var guests: Set<[UInt8]> = []
    /// 틀린 코드와 그 코드가 처음 들어온 때.
    private var wrongCodes: [[UInt8]: ContinuousClock.Instant] = [:]

    init(code: String) {
        self.code = Array(code.utf8)
    }

    mutating func judge(_ tried: [UInt8], from peer: [UInt8], at now: ContinuousClock.Instant = .now) -> Verdict {
        wrongCodes = wrongCodes.filter { now - $0.value < Self.memory }
        if !guests.contains(peer) && wrongCodes.count >= Self.limit { return .refused }
        if tried == code {
            guests.insert(peer)
            return .right
        }
        guests.remove(peer)
        if wrongCodes[tried] == nil { wrongCodes[tried] = now }
        return .wrong
    }
}
