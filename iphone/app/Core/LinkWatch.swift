import Foundation

/// 탭이 들어온 이 iPhone의 주소들을 지켜본다. 케이블로 온 연결에는 주소가 없고(nil), 언제나 쓸 수 있다.
///
/// Wi-Fi에서 잠깐 떨어졌다가 같은 주소로 돌아오면, 그사이 다른 Wi-Fi에 다녀왔더라도 연결은 그대로 이어진다.
/// 그래서 주소가 사라져도 바로 끊지 않는다. 보내던 것이 있는 연결은 시스템이 먼저 포기하기도 한다. macOS에서는 18초쯤 걸렸다.
struct LinkWatch {
    /// 탭도 iPhone을 잃은 지 60초가 지나면 옛 연결을 버린다.
    static let patience = Duration.seconds(60)

    private struct Stay {
        var lastSeen: ContinuousClock.Instant
        var isHere = true
        /// 사라졌다가 돌아온 때.
        var returned: ContinuousClock.Instant?
    }

    private var stays: [[UInt8]: Stay] = [:]

    /// 지금 있는 주소를 모두 본다.
    mutating func see(_ addresses: [[UInt8]], at now: ContinuousClock.Instant) {
        for (address, stay) in stays where !addresses.contains(address) {
            stays[address] = now - stay.lastSeen <= Self.patience ? Stay(lastSeen: stay.lastSeen, isHere: false) : nil
        }
        for address in addresses {
            let old = stays[address]
            stays[address] = Stay(lastSeen: now, returned: old?.isHere == false ? now : old?.returned)
        }
    }

    /// 이 주소로 온 연결을 더 지켜야 하는지.
    func keeps(_ address: [UInt8]?) -> Bool {
        address.map { stays[$0] != nil } ?? true
    }

    func isHere(_ address: [UInt8]?) -> Bool {
        address.map { stays[$0]?.isHere ?? false } ?? true
    }

    /// 이 주소로 온 연결이 있으면 탭도 있다고 해도 되는지. lastActivity는 무엇이든 마지막으로 오간 때이다.
    ///
    /// 지켜 둔 연결은 그사이 탭이 떠났어도 남는다. 탭 앱은 10초마다 다시 로그인하므로, 돌아온 뒤로 20초 동안 아무것도 오가지 않으면
    /// 탭이 없는 것으로 본다. 떠난 탭의 연결은 시스템이 2분쯤 뒤에 버리니, 3분이 지나도 남아 있으면 조용한 탭이 있는 것이다.
    func hasTablet(at address: [UInt8]?, lastActivity: ContinuousClock.Instant?, now: ContinuousClock.Instant) -> Bool {
        guard isHere(address) else { return false }
        guard let returned = address.flatMap({ stays[$0]?.returned }), now - returned < .seconds(180) else { return true }
        return now - max(returned, lastActivity ?? returned) < .seconds(20)
    }
}
