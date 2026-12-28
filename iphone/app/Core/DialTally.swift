import Foundation

/// 탭에 건 연결들이 어떻게 되었는지 모았다가 시험 기록에 한 줄로 적는다.
struct DialTally {
    var used = 0
    /// 탭이 새 이름으로 옮긴 횟수.
    var moves = 0
    private var ready = (byName: 0, byAddress: 0)
    private var time = (total: Duration.zero, longest: Duration.zero)
    private var interfaces: Set<String> = []
    private var failed: [String: Int] = [:]
    private var lost: [String: Int] = [:]
    private var lastLine: ContinuousClock.Instant?

    mutating func countReady(byName: Bool, after duration: Duration, over interface: String?) {
        if byName { ready.byName += 1 } else { ready.byAddress += 1 }
        time = (time.total + duration, max(time.longest, duration))
        if let interface { interfaces.insert(interface) }
    }

    /// afterHello는 이어져서 비밀값을 보낸 바로 뒤에 끊겼다는 뜻이다.
    mutating func countFailed(byName: Bool, because ending: CallEnding, afterHello: Bool) {
        failed["\(byName ? "이름으로" : "주소로") \(afterHello ? "비밀값을 보내자 " : "")\(Self.text(ending))", default: 0] += 1
    }

    mutating func countLost(because ending: CallEnding) {
        lost[Self.text(ending), default: 0] += 1
    }

    /// 실패했거나 끊겼거나 옮긴 것이 있으면 10초마다, 없으면 1분마다 적는다. 탭은 쉴 때도 10초마다 하나씩 써 본다.
    func isDue(at now: ContinuousClock.Instant) -> Bool {
        guard let lastLine else { return true }
        return now - lastLine >= .seconds(failed.isEmpty && lost.isEmpty && moves == 0 ? 60 : 10)
    }

    /// 지난번에 적은 뒤로 아무 일도 없었으면 nil.
    mutating func takeLine(at now: ContinuousClock.Instant, spares: Int, unusable: Int) -> String? {
        let count = ready.byName + ready.byAddress
        guard used + count + failed.count + lost.count + moves > 0 else { return nil }
        var parts: [String] = moves > 0 ? ["탭이 새 이름으로 옮김 \(moves)번"] : []
        if count > 0 {
            var details = [(ready.byName, "이름으로"), (ready.byAddress, "주소로")].filter { $0.0 > 0 }.map { "\($0.1) \($0.0)" }
            details += ["평균 \(Self.text(time.total / count))", "최대 \(Self.text(time.longest))"] + interfaces.sorted()
            parts.append("접속됨 \(count)번(\(details.joined(separator: ", ")))")
        }
        for (name, counts) in [("접속 안 됨", failed), ("끊긴 여분", lost)] where !counts.isEmpty {
            let details = counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
            parts.append("\(name) \(counts.values.reduce(0, +))번(\(details.joined(separator: ", ")))")
        }
        parts.append("탭이 쓴 것 \(used)개")
        parts.append("지금 여분 \(spares)개\(unusable > 0 ? "와 쓸 수 없게 된 것 \(unusable)개" : "")")
        self = DialTally()
        lastLine = now
        return parts.joined(separator: ", ")
    }

    private static func text(_ ending: CallEnding) -> String {
        switch ending {
        case .closed: return "탭이 닫음"
        case .broken(let reason): return reason
        case .stranger: return "열쇠가 다름"
        }
    }

    private static func text(_ duration: Duration) -> String {
        String(format: "%.2f초", duration / .seconds(1))
    }
}
