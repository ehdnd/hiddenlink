import Foundation

/// 탭에 건 연결이 끝난 까닭.
enum CallEnding: Equatable {
    /// 탭이 닫았다.
    case closed
    /// 이어지지 않았거나 끊어졌다.
    case broken(String)
    /// 열쇠가 다르다. 짝을 지은 탭이 아니다.
    case stranger
}

/// 에어드롭 통로에서 탭에 걸 연결들을 정한다. 시계도 네트워크도 모른다. 일어난 일을 들으면 next가 다음에 할 일을 말한다.
///
/// 처음에는 봉주르 이름으로 하나만 건다. 우리 탭이 맞으면 여분을 채우면서 그 연결에서 얻은 주소로도 하나를 걸어 본다.
/// 이름은 iPhone이 잠기면 사라지므로, 주소로도 되면 그때부터는 주소로 건다. 한쪽으로 되지 않으면 다른 쪽으로 건다.
/// 이름이 사라진 뒤에도 그 이름으로 걸 수 있는지는 알 수 없어서, 주소로 되지 않으면 그것도 해 본다.
struct DialPlan<Place: Hashable> {
    typealias Instant = ContinuousClock.Instant

    struct Call {
        /// 건 곳. 이름이거나 그 이름에서 얻은 주소다.
        let place: Place
        let name: Place
        let start: Instant
        var readyAt: Instant?
        /// 이어진 상대의 주소.
        var address: Place?
        /// 탭이 비밀값을 받아 주었다.
        var isAccepted = false
        var isViable = true
        /// 이어지기를 기다리는 동안 들은 까닭.
        var trouble: String?

        var isByName: Bool { place == name }
    }

    /// 늘 열어 두는 여분의 연결. 한꺼번에 거는 연결도 이보다 많지 않다.
    static var size: Int { 24 }
    /// 이 안에 이어지지 않으면 그만둔다.
    static var patience: Duration { .seconds(6) }
    /// 비밀값을 보내고 이만큼 끊기지 않으면 탭이 받아 준 것이다. 탭이 바로 쓰기 시작하면 기다리지 않는다.
    static var probation: Duration { .seconds(2) }
    /// 비밀값을 보낼 때마다 이만큼 연달아 끊으면 짝이 아닌 것으로 본다. 그 뒤로는 드물게만 건다.
    static var tolerableHangUps: Int { 3 }

    /// 걸고 있거나 이어 둔 연결. 탭이 쓰기 시작한 것은 빠진다.
    var calls: [Int: Call] = [:]
    var tally = DialTally()
    /// 이어져 있다는 것을 확인한 횟수. 방금 늘었으면 지금 정말 이어져 있다. state는 끊긴 뒤에도 45초까지 open일 때가 있다.
    private(set) var proofs = 0
    /// 이때까지는 새로 걸지 않는다.
    private(set) var retry: Instant?

    private var lastID = 0
    private var drops: [Int] = []

    /// 봉주르가 지금 보여 주는 이름 가운데 걸어 볼 것. 새것이 앞이다.
    private(set) var names: [Place] = []
    private var seen: Set<Place> = []
    /// 새로 보여서 바로 걸어 볼 이름.
    private var fresh: [Place] = []
    private var strangers: Set<Place> = []
    /// 우리 탭의 주소, 그것을 알려 준 이름, 그 주소로 걸어 본 결과. 걸어 보지 않았으면 works가 nil이다.
    /// 통로나 포트가 바뀌면 이름도 바뀌므로, 이름이 같으면 같은 자리다.
    private var address: (place: Place, name: Place, works: Bool?)?
    /// 이름이나 연결이 마지막으로 있던 때. 그 뒤로 2분이 지나면 옛 주소도 버린다.
    private var lastSign: Instant

    /// 마지막으로 건 것이 되었다. 여분을 한꺼번에 채워도 된다.
    private var isProven = false
    /// 몇 번째 후보에 걸 차례인지.
    private var turn = 0
    private var failures = 0
    private var hangUps = 0
    private var lastFailure: Instant?

    init(at now: Instant) {
        lastSign = now
    }

    /// 이어 둔 연결을 다 버리고 처음부터 다시 한다. 번호는 이어 가야 버린 연결의 소식이 새 연결의 것으로 들리지 않는다.
    mutating func restart(at now: Instant, withSameTablet isSame: Bool) {
        var plan = DialPlan(at: now)
        (plan.lastID, plan.tally, plan.proofs) = (lastID, tally, proofs)
        if isSame { (plan.address, plan.strangers) = (address, strangers) }
        self = plan
    }

    var state: ServerStatus.AirDrop {
        let accepted = calls.values.filter(\.isAccepted)
        // 여분을 다 써서 채우고 있을 뿐이면 끊긴 것이 아니다.
        if accepted.contains(where: \.isViable) || isProven && accepted.isEmpty && target != nil { return .open }
        if hangUps >= Self.tolerableHangUps || target == nil && !strangers.isDisjoint(with: seen) { return .refused }
        return target == nil ? .searching : .connecting
    }

    /// 탭이 바로 쓸 수 있는 연결의 수.
    var spares: Int { calls.values.filter { $0.readyAt != nil && $0.isViable }.count }

    mutating func takeLine(at now: Instant) -> String? {
        tally.takeLine(at: now, spares: spares, unusable: calls.values.filter { $0.readyAt != nil && !$0.isViable }.count)
    }

    /// 아는 주소로는 되지 않아서 이름을 찾아야 한다.
    var needsName: Bool { names.isEmpty && (retry != nil || target == nil) }

    // MARK: 일어난 일

    /// 봉주르가 지금 보여 주는 이름 모두. 새 이름이 있으면 true.
    @discardableResult
    mutating func see(_ seen: Set<Place>) -> Bool {
        self.seen = seen
        names.removeAll { !seen.contains($0) }
        let new = seen.subtracting(names).subtracting(strangers)
        guard !new.isEmpty else { return false }
        names.insert(contentsOf: new, at: 0)
        fresh += new
        (turn, failures, hangUps, retry) = (0, 0, 0, nil)
        return true
    }

    /// 이어져서 비밀값을 보냈다.
    mutating func callIsReady(_ id: Int, at address: Place?, over interface: String?, now: Instant) {
        guard var call = calls[id] else { return }
        call.readyAt = now
        call.isViable = true  // 이어지기 전에 들은 것은 상관없다.
        call.address = call.isByName ? address : call.place
        call.isAccepted = isProven  // 받아 주는 것을 이미 보았으면 더 지켜볼 것이 없다.
        calls[id] = call
        tally.countReady(byName: call.isByName, after: now - call.start, over: interface)
        if isProven { accept(call) }
    }

    /// 탭이 쓰기 시작했다.
    mutating func callWasUsed(_ id: Int) {
        guard let call = calls.removeValue(forKey: id) else { return }
        tally.used += 1
        accept(call)
    }

    mutating func callDidEnd(_ id: Int, _ ending: CallEnding, now: Instant) {
        guard let call = calls.removeValue(forKey: id) else { return }
        guard !call.isAccepted else {
            tally.countLost(because: ending)
            if call.isViable || !calls.values.contains(where: { $0.isAccepted && $0.isViable }) { lose(at: now) }
            return
        }
        tally.countFailed(byName: call.isByName, because: ending, afterHello: call.readyAt != nil)
        if ending != .stranger { return fail(call, at: now) }
        if call.isByName {
            strangers.insert(call.place)
            names.removeAll { $0 == call.place }
        }
        if call.name == address?.name { address = nil }
    }

    /// 1초마다 부른다. isInUse는 탭이 쓰는 연결이 있는지다.
    mutating func tick(at now: Instant, isInUse: Bool) {
        for id in calls.keys.sorted() {
            guard let call = calls[id] else { continue }
            if let readyAt = call.readyAt {
                guard !call.isAccepted, now - readyAt >= Self.probation else { continue }
                calls[id]?.isAccepted = true
                accept(call)
            } else if now - call.start >= Self.patience {
                drop(id)
                tally.countFailed(byName: call.isByName, because: .broken(call.trouble ?? "시간 초과"), afterHello: false)
                fail(call, at: now)
            }
        }
        if isInUse || spares > 0 || !names.isEmpty {
            lastSign = now
        } else if now - lastSign >= .seconds(120) {
            address = nil
        }
    }

    // MARK: 할 일

    /// 지금 걸 연결과 그만둘 연결. 무슨 일이 있을 때마다 부른다.
    mutating func next(at now: Instant) -> (dials: [(id: Int, place: Place)], drops: [Int]) {
        var places = Array(fresh.prefix(Self.size))
        fresh = []
        if let target, now >= retry ?? now {
            if isProven {
                let open = calls.values.filter { $0.readyAt == nil || $0.isViable }.count
                // 쓸 수 없게 된 여분은 깨어날 수도 있어서 놓아두지만, 그런 것이 끝없이 늘게 하지는 않는다.
                let room = min(Self.size - open, 2 * Self.size - calls.count) - places.count
                places += Array(repeating: target, count: max(0, room))
                if let address, address.works == nil, room > 0, !calls.values.contains(where: { $0.place == address.place }) {
                    places[places.count - 1] = address.place
                }
            } else if !places.contains(target), !calls.values.contains(where: { $0.place == target && !$0.isAccepted }) {
                places.append(target)
            }
        }
        // 새 이름은 자리가 없어도 바로 건다. 그만큼 옛 주소에 걸던 것을 그만둔다.
        let dialing = calls.filter { $0.value.readyAt == nil }.keys.sorted()
        dialing.prefix(max(0, dialing.count + places.count - Self.size)).forEach { drop($0) }

        let dials = places.map { place -> (id: Int, place: Place) in
            lastID += 1
            let name = address.flatMap { $0.place == place ? $0.name : nil }
            calls[lastID] = Call(place: place, name: name ?? place, start: now)
            return (lastID, place)
        }
        defer { drops = [] }
        return (dials, drops)
    }

    /// 다음에 걸 곳.
    private var target: Place? {
        var places = names
        if let address {
            if places.isEmpty { places = [address.name] }
            places.insert(address.place, at: address.works == true ? 0 : places.count)
        }
        return places.isEmpty ? nil : places[turn % places.count]
    }

    private mutating func drop(_ id: Int) {
        calls[id] = nil
        drops.append(id)
    }

    private mutating func accept(_ call: Call) {
        proofs += 1
        (isProven, failures, hangUps, retry) = (true, 0, 0, nil)
        if call.name != address?.name, let place = call.address {
            if address != nil { tally.moves += 1 }
            address = (place, call.name, nil)
            // 탭이 자리를 옮겼다. 앞의 자리에 이어 두었거나 걸던 것은 버린다. 그사이 더 새로 보인 이름에 걸던 것은 놓아둔다.
            let newer = names.prefix { $0 != call.name }
            for (id, old) in calls where old.name != call.name && !newer.contains(old.name) { drop(id) }
        }
        if !call.isByName {
            address?.works = true
            turn = 0
        } else if address?.works != true {
            turn = names.firstIndex(of: call.place) ?? 0
        }
    }

    private mutating func fail(_ call: Call, at now: Instant) {
        let wasNext = call.place == target
        let hadWorkingAddress = address?.works == true
        if call.place == address?.place { address?.works = false }
        // 함께 건 것들이 함께 실패하면 한 번으로 친다. 지금 걸 차례가 아닌 곳의 실패는 세지 않는다.
        guard wasNext, call.start >= lastFailure ?? call.start else { return }
        lastFailure = now
        isProven = false
        failures += 1
        let didHangUp = call.readyAt != nil
        if didHangUp { hangUps += 1 }
        turn = hadWorkingAddress ? 0 : turn + 1
        let isRefused = didHangUp && hangUps >= Self.tolerableHangUps
        retry = now + (isRefused ? .seconds(30) : .milliseconds(250 << min(failures - 1, 4)))
    }

    /// 이어 둔 연결이 끊겼다. 통로가 사라진 것일 수 있으니 한꺼번에 채우지 않고 하나만 걸어 본다.
    private mutating func lose(at now: Instant) {
        guard isProven else { return }
        isProven = false
        turn = 0
        lastFailure = now
        retry = now + .milliseconds(250)
    }
}
