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

    /// 이 주소로 온 연결이 있으면 탭도 있다고 해도 되는지. lastHeard는 탭이 그 연결로 무엇이든 마지막으로 보낸 때이고,
    /// lastActivity는 어느 쪽으로든 무엇이 마지막으로 지나간 때이다.
    ///
    /// 지켜 둔 연결은 그사이 탭이 떠났어도 남는다. 주소가 돌아온 뒤에 탭이 보낸 것이 있으면 있는 것이다. 인터넷이 보낸 것은
    /// 받을 탭이 없어도 시스템이 그 연결을 포기할 때까지는 지나가므로, 돌아온 때나 마지막으로 지나간 때부터 20초까지만 있다고 본다.
    /// 탭 앱은 받는 것이 없으면 10초마다 다시 로그인하니 그 안에 알 수 있다.
    func hasTablet(at address: [UInt8]?, lastHeard: ContinuousClock.Instant, lastActivity: ContinuousClock.Instant,
                   now: ContinuousClock.Instant) -> Bool {
        guard isHere(address) else { return false }
        guard let returned = address.flatMap({ stays[$0]?.returned }), lastHeard < returned else { return true }
        return now - max(returned, lastActivity) < .seconds(20)
    }
}
