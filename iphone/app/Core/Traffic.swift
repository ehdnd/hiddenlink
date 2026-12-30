import Foundation

/// 지나간 바이트 수와 초당 속도.
final class Traffic {
    enum Direction {
        /// 탭에서 인터넷으로.
        case up
        /// 인터넷에서 탭으로.
        case down
    }

    private(set) var up = 0
    private(set) var down = 0
    private(set) var upPerSecond = 0
    private(set) var downPerSecond = 0
    /// 무엇이든 마지막으로 오간 때. 속도처럼 1초마다 잰다.
    private(set) var lastActivity: ContinuousClock.Instant?

    private var last: (up: Int, down: Int, at: ContinuousClock.Instant)?

    func count(_ bytes: Int, _ direction: Direction) {
        switch direction {
        case .up: up += bytes
        case .down: down += bytes
        }
    }

    func measureSpeed(at now: ContinuousClock.Instant) {
        if let last {
            let seconds = (now - last.at) / .seconds(1)
            guard seconds > 0 else { return }
            upPerSecond = Int(Double(up - last.up) / seconds)
            downPerSecond = Int(Double(down - last.down) / seconds)
            if (up, down) != (last.up, last.down) { lastActivity = now }
        }
        last = (up, down, now)
    }

    /// 834B, 12KB, 3.4MB처럼 짧게.
    static func text(bytes: Int) -> String {
        var value = Double(bytes)
        var unit = "B"
        for next in ["KB", "MB", "GB", "TB"] where value >= 999.5 {
            value /= 1000
            unit = next
        }
        let digits = unit == "B" || value >= 99.95 ? 0 : 1
        return String(format: "%.\(digits)f", value) + unit
    }
}
