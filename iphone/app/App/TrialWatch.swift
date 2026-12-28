import Foundation

/// 서버의 모습이 달라질 때 시험 기록에 적을 말을 고른다.
struct TrialWatch {
    private var last: ServerStatus?
    private var connectedSince = ContinuousClock.now
    private var minute = (up: 0, down: 0, bestUp: 0, bestDown: 0)

    /// 처음 부를 때는 지금 모습을 모두 적는다.
    mutating func see(_ status: ServerStatus, at now: ContinuousClock.Instant = .now) -> [String] {
        var lines: [String] = []
        if status.airDrop != last?.airDrop { lines.append("에어드롭 통로: \(status.airDropText)") }
        if status.way != last?.way {
            if last?.way != nil { lines.append("탭과 끊김, \((now - connectedSince).components.seconds)초 동안 이어져 있었음") }
            if let way = status.way { lines.append("탭이 연결됨, \(Self.text(way))") }
            connectedSince = now
        }
        if status.cellular != last?.cellular { lines.append("셀룰러: \(status.cellularText)") }
        if status.hasVpn != last?.hasVpn { lines.append("VPN: \(status.hasVpn ? "켜짐" : "꺼짐")") }
        let isOnWiFi = status.linkAddress != nil
        if last.map({ ($0.linkAddress != nil) != isOnWiFi }) ?? true { lines.append("Wi-Fi: \(isOnWiFi ? "연결됨" : "연결 안 됨")") }
        minute.up += status.up - (last ?? status).up
        minute.down += status.down - (last ?? status).down
        minute.bestUp = max(minute.bestUp, status.upPerSecond)
        minute.bestDown = max(minute.bestDown, status.downPerSecond)
        last = status
        return lines
    }

    /// 1분마다 부른다. 그동안 오간 것이 없으면 nil.
    mutating func minuteDidPass() -> String? {
        defer { minute = (0, 0, 0, 0) }
        guard minute.up + minute.down > 0 else { return nil }
        return "1분 동안 탭이 받은 양 \(Traffic.text(bytes: minute.down)), 보낸 양 \(Traffic.text(bytes: minute.up))"
            + ", 가장 빠를 때 받기 \(Traffic.text(bytes: minute.bestDown))/초, 보내기 \(Traffic.text(bytes: minute.bestUp))/초"
    }

    private static func text(_ way: TabletWay) -> String {
        switch way {
        case .network: return "Wi-Fi로"
        case .cable: return "케이블로"
        case .airDrop: return "에어드롭 통로로"
        }
    }
}
