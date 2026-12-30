import Foundation

/// Wi-Fi로 온 연결이 쓰는 이 iPhone의 주소를 지켜본다.
///
/// Wi-Fi에서 잠깐 떨어졌다가 같은 주소로 돌아오면 연결은 그대로 이어진다. 그래서 주소가 사라져도 바로 끊지 않는다.
/// 보내던 것이 있는 연결은 시스템이 먼저 포기하기도 한다. macOS에서는 18초쯤 걸렸다.
struct LinkWatch {
    /// 탭도 iPhone을 잃은 지 60초가 지나면 옛 연결을 버린다.
    static let patience = Duration.seconds(60)

    /// 쓰던 주소가 사라져서 돌아오기를 기다린다.
    private(set) var isAway = false
    private var last: (address: [UInt8], time: ContinuousClock.Instant)?

    /// 지금의 주소를 본다. 옛 주소로 온 연결을 이제 끊어야 하면 true.
    mutating func see(_ address: [UInt8]?, at now: ContinuousClock.Instant) -> Bool {
        if let last, address != last.address {
            // 스스로 정한 주소(169.254.x.x)는 DHCP의 답을 기다리는 동안만 쓴다. 곧 옛 주소를 다시 받을 수 있다.
            let isMissing = address?.starts(with: [169, 254]) ?? true
            isAway = isMissing && now - last.time <= Self.patience
            if isAway { return false }
            self.last = address.map { ($0, now) }
            return true
        }
        last = address.map { ($0, now) }
        isAway = false
        return false
    }
}
