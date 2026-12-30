import Foundation

var checks = 0
var failures = 0

func expect<T: Equatable>(_ got: T, _ wanted: T, _ name: String = "", line: Int = #line) {
    checks += 1
    guard got != wanted else { return }
    failures += 1
    print("main.swift:\(line): \(name)\n  got    \(got)\n  wanted \(wanted)")
}

func bytes(_ values: UInt8...) -> Data {
    Data(values)
}

func text(_ string: String) -> Data {
    Data(string.utf8)
}

func join(_ parts: Data...) -> Data {
    parts.reduce(into: Data()) { $0.append($1) }
}

/// 같은 바이트열을 한꺼번에, 한 바이트씩, 그리고 아무렇게나 잘라 넣는다.
func chunkings(of data: Data) -> [[Data]] {
    var result = [[data], data.map { Data([$0]) }]
    for _ in 0..<200 {
        var chunks: [Data] = []
        var rest = data
        while !rest.isEmpty {
            let size = Int.random(in: 1...rest.count)
            chunks.append(Data(rest.prefix(size)))
            rest = Data(rest.dropFirst(size))
        }
        result.append(chunks)
    }
    return result
}

// MARK: SOCKS5 협상

func socksHost(_ name: String) -> Data {
    join(bytes(3, UInt8(name.utf8.count)), text(name))
}

func login(user: String = "tab", code: String = "012345") -> Data {
    join(bytes(1, UInt8(user.utf8.count)), text(user), bytes(UInt8(code.utf8.count)), text(code))
}

func testHandshake() {
    typealias Action = SocksHandshake.Action
    let greeting = bytes(5, 2, 0, 2)
    let greeted = Action.send(bytes(5, 2))
    let rejected = Action.rejectCode(bytes(1, 1))

    func check(_ name: String, _ input: Data, _ wanted: [Action], line: Int = #line) {
        for chunks in chunkings(of: input) {
            var handshake = SocksHandshake { $0 == Array("012345".utf8) ? .right : .wrong }
            expect(chunks.flatMap { handshake.feed($0) }, wanted, name, line: line)
        }
    }
    func checkRequest(_ name: String, _ request: Data, _ wanted: Action, line: Int = #line) {
        check(name, join(greeting, login(), request), [greeted, .send(bytes(1, 0)), wanted], line: line)
    }
    func failure(_ reply: UInt8) -> Action {
        .close(bytes(5, reply, 0, 1, 0, 0, 0, 0, 0, 0))
    }

    for (command, inFrames) in [(1, false), (0x81, true)] as [(UInt8, Bool)] {
        checkRequest("IPv4", bytes(5, command, 0, 1, 93, 184, 216, 34, 1, 187),
                     .connect(Destination(host: .ipv4([93, 184, 216, 34]), port: 443), inFrames: inFrames))
        checkRequest("IPv6", join(bytes(5, command, 0, 4), Data(1...16), bytes(0, 80)),
                     .connect(Destination(host: .ipv6(Array(1...16)), port: 80), inFrames: inFrames))
        checkRequest("name", join(bytes(5, command, 0), socksHost("example.com"), bytes(0, 80)),
                     .connect(Destination(host: .name("example.com"), port: 80), inFrames: inFrames))
    }
    for command: UInt8 in [0, 0x80, 0x82, 0xff] {
        checkRequest("command \(command)", bytes(5, command, 0, 1, 1, 2, 3, 4, 0, 80), failure(7))
    }
    checkRequest("bind", bytes(5, 2, 0, 1, 1, 2, 3, 4, 0, 80), failure(7))
    checkRequest("udp associate", bytes(5, 3, 0, 1, 0, 0, 0, 0, 0, 0), failure(7))
    checkRequest("address type", bytes(5, 1, 0, 2, 1, 2, 3, 4), failure(8))
    checkRequest("empty name", bytes(5, 1, 0, 3, 0, 0, 80), failure(1))
    checkRequest("zero in name", bytes(5, 1, 0, 3, 2, 97, 0, 0, 80), failure(1))
    checkRequest("name is not UTF-8", bytes(5, 1, 0, 3, 1, 0xff, 0, 80), failure(1))
    checkRequest("request version", bytes(4, 1, 0, 1), .close(Data()))

    check("wrong code", join(greeting, login(code: "012346")), [greeted, rejected])
    check("longer code", join(greeting, login(code: "0123450")), [greeted, rejected])
    check("wrong user", join(greeting, login(user: "tap")), [greeted, rejected])
    check("empty login", join(greeting, login(user: "", code: "")), [greeted, rejected])
    check("login version", join(greeting, bytes(5, 1)), [greeted, .close(Data())])
    check("no password method", bytes(5, 1, 0), [.close(bytes(5, 0xff))])
    check("no method", bytes(5, 0), [.close(bytes(5, 0xff))])
    check("SOCKS4", bytes(4, 1, 0, 80), [.close(Data())])
    check("HTTP", text("GET / HTTP/1.1\r\n\r\n"), [.close(Data())])

    var handshake = SocksHandshake { _ in .right }
    expect(handshake.isWaitingForCode, false)
    _ = handshake.feed(greeting)
    expect(handshake.isWaitingForCode, true)
    _ = handshake.feed(join(login(), bytes(5, 1, 0, 1, 1, 1, 1, 1, 0, 80), text("GET")))
    expect(handshake.isWaitingForCode, false)
    expect(handshake.takeRemainder(), text("GET"), "early data")

    var refusing = SocksHandshake { _ in .refused }
    expect(refusing.feed(join(greeting, login(), bytes(5, 1, 0))), [greeted, .close(Data())], "refused")
}

func testCodeGuard() {
    let start = ContinuousClock.now
    let (tablet, stranger): ([UInt8], [UInt8]) = ([192, 168, 1, 1], [192, 168, 1, 7])
    func code(_ number: Int) -> [UInt8] { Array(String(format: "%06d", number).utf8) }

    var codes = CodeGuard(code: "012345")
    expect(codes.judge(code(12345), from: tablet, at: start), .right)
    for number in 0..<50 {
        expect(codes.judge(code(number), from: stranger, at: start), number < CodeGuard.limit ? .wrong : .refused)
    }
    expect(codes.judge(code(12345), from: stranger, at: start), .refused, "the right code from a stranger")
    expect(codes.judge(code(0), from: stranger, at: start), .wrong, "a code known to be wrong")
    expect(codes.judge(code(12345), from: tablet, at: start), .right, "a device that knew the code")
    expect(codes.judge(code(777), from: tablet, at: start), .wrong, "its one guess")
    expect(codes.judge(code(12345), from: tablet, at: start), .refused, "now a stranger again")
    let later = start + CodeGuard.memory
    expect(codes.judge(code(12345), from: stranger, at: later), .right, "after a while")

    var outdated = CodeGuard(code: "012345")
    for _ in 0..<50 { expect(outdated.judge(code(9), from: tablet, at: start), .wrong) }
    expect(outdated.judge(code(12345), from: tablet, at: start), .right, "an outdated code counts once")
}

func testReplies() {
    expect(SocksReply(.ECONNREFUSED), .refused)
    expect(SocksReply(.ETIMEDOUT), .timedOut)
    expect(SocksReply(.ENETDOWN), .networkUnreachable)
    expect(SocksReply(.ENETUNREACH), .networkUnreachable)
    expect(SocksReply(.EHOSTUNREACH), .hostUnreachable)
    expect(SocksReply(.EPERM), .generalFailure)
    expect(SocksReply.succeeded.message, bytes(5, 0, 0, 1, 0, 0, 0, 0, 0, 0))
}

// MARK: 프레임으로 주고받는 연결

func testFrames() {
    let long = Data((0..<FrameCodec.maximumLength).map { UInt8(truncatingIfNeeded: $0) })
    let stream = join(bytes(0, 0, 0, 3), text("abc"), bytes(0, 0, 0, 1), text("d"), bytes(0, 0, 0, 0))
    for chunks in chunkings(of: stream) {
        var codec = FrameCodec()
        expect(try? chunks.reduce(into: Data()) { $0.append(try codec.decode($1)) }, text("abcd"), "decode")
        expect(codec.hasEnded, true, "the end")
    }

    var codec = FrameCodec()
    expect(try? codec.decode(bytes(0, 0, 0, 3, 97)), text("a"), "the first byte of a frame does not wait for the others")
    expect(try? codec.decode(join(text("bc"), bytes(0, 1, 0, 0), long)), join(text("bc"), long), "the longest frame")
    expect(codec.hasEnded, false)
    expect(try? codec.decode(Data()), Data(), "nothing")

    for broken in [bytes(0, 1, 0, 1), bytes(0xff, 0xff, 0xff, 0xff), bytes(0, 0, 0, 0, 0)] {
        for chunks in chunkings(of: broken) {
            var codec = FrameCodec()
            expect(try? chunks.reduce(into: Data()) { $0.append(try codec.decode($1)) }, nil, "broken stream")
        }
    }

    expect(FrameCodec.encode(text("abc"), isLast: false), join(bytes(0, 0, 0, 3), text("abc")))
    expect(FrameCodec.encode(text("abc"), isLast: true), join(bytes(0, 0, 0, 3), text("abc"), bytes(0, 0, 0, 0)))
    expect(FrameCodec.encode(Data(), isLast: true), bytes(0, 0, 0, 0))
    expect(FrameCodec.encode(Data(), isLast: false), Data())
    expect(FrameCodec.encode(join(long, text("e")), isLast: false),
           join(bytes(0, 1, 0, 0), long, bytes(0, 0, 0, 1), text("e")), "more than the longest frame")
}

// MARK: UDP over TCP

func testUot() {
    let datagrams = [
        Datagram(remote: Destination(host: .ipv4([1, 1, 1, 1]), port: 53), payload: text("query")),
        Datagram(remote: Destination(host: .ipv6(Array(1...16)), port: 443), payload: Data(repeating: 7, count: 300)),
        Datagram(remote: Destination(host: .name("stun.example"), port: 3478), payload: Data()),
    ]
    let frames = join(bytes(0, 1, 1, 1, 1, 0, 53, 0, 5), text("query"),
                      bytes(1), Data(1...16), bytes(1, 187, 1, 44), Data(repeating: 7, count: 300),
                      bytes(2, 12), text("stun.example"), bytes(13, 150, 0, 0))
    for chunks in chunkings(of: join(bytes(0, 1, 0, 0, 0, 0, 0, 0), frames)) {
        var codec = UotCodec()
        expect(try? chunks.flatMap { try codec.decode($0) }, datagrams, "address in every frame")
        expect(datagrams.reduce(into: Data()) { $0.append(codec.encode($1)) }, frames, "encode")
    }

    let remote = Destination(host: .name("dns.example"), port: 53)
    for chunks in chunkings(of: join(bytes(1), socksHost("dns.example"), bytes(0, 53, 0, 2, 104, 105, 0, 0))) {
        var codec = UotCodec()
        let wanted = [Datagram(remote: remote, payload: text("hi")), Datagram(remote: remote, payload: Data())]
        expect(try? chunks.flatMap { try codec.decode($0) }, wanted, "fixed address")
        expect(codec.encode(wanted[0]), bytes(0, 2, 104, 105), "encode without address")
    }

    for (header, accepted) in [(bytes(0, 1, 9, 9, 9, 9, 0, 53), [true, true, true]),
                               (bytes(1, 1, 9, 9, 9, 9, 0, 53), [true, false, false]),
                               (join(bytes(1, 3, 7), text("9.9.9.9"), bytes(0, 53)), [true, false, false])] {
        var codec = UotCodec()
        expect(try? codec.decode(header), [], "header")
        let senders = [([9, 9, 9, 9], 53), ([9, 9, 9, 9], 54), ([9, 9, 9, 8], 53)] as [([UInt8], UInt16)]
        expect(senders.map { codec.accepts(from: Destination(host: .ipv4($0.0), port: $0.1)) }, accepted, "senders")
    }

    let largest = Data(repeating: 1, count: 65535)
    var codec = UotCodec()
    expect(try? codec.decode(join(bytes(1, 1, 1, 1, 1, 1, 0, 53, 0xff, 0xff), largest)).map(\.payload), [largest], "largest")

    for broken in [bytes(0, 2), bytes(0, 1, 0, 0, 0, 0, 0, 0, 3), bytes(1, 3, 0)] {
        var codec = UotCodec()
        expect(try? codec.decode(broken), nil, "broken stream")
    }
}

// MARK: 목적지

/// 앞뒤 바이트만 적고 나머지를 0으로 채운 IPv6 주소.
func ipv6(_ start: [UInt8], _ end: [UInt8] = []) -> [UInt8] {
    var address = [UInt8](repeating: 0, count: 16)
    address.replaceSubrange(..<start.count, with: start)
    address.replaceSubrange((16 - end.count)..., with: end)
    return address
}

func testDestinations() {
    let mask64 = [UInt8](repeating: 255, count: 8) + [UInt8](repeating: 0, count: 8)
    let wifi = [Subnet(address: [192, 168, 49, 50], mask: [255, 255, 255, 0]),
                Subnet(address: ipv6([0x20, 1, 0xd, 0xb8]), mask: mask64)]
    let local: [Destination.Host] = [
        .ipv4([127, 0, 0, 1]), .ipv4([127, 255, 0, 1]), .ipv4([0, 0, 0, 0]), .ipv4([169, 254, 3, 4]),
        .ipv4([224, 0, 0, 251]), .ipv4([239, 255, 255, 250]), .ipv4([255, 255, 255, 255]),
        .ipv4([192, 168, 49, 1]), .ipv4([192, 168, 49, 255]),
        .ipv6(ipv6([])), .ipv6(ipv6([], [1])), .ipv6(ipv6([0xfe, 0x80], [1])), .ipv6(ipv6([0xff, 2], [1])),
        .ipv6(ipv6([], [255, 255, 127, 0, 0, 1])), .ipv6(ipv6([0x20, 1, 0xd, 0xb8], [9, 9])),
        .name("localhost"), .name("LocalHost."), .name("a.localhost"), .name("printer.local"), .name("printer.LOCAL."),
        .name("127.0.0.1"), .name("127.1"), .name("0x7f.1"), .name("2130706433"), .name("::1"), .name("fe80::1%en0"),
        .name("::ffff:192.168.49.1"), .name("192.168.49.7"), .name("."),
    ]
    let remote: [Destination.Host] = [
        .ipv4([1, 1, 1, 1]), .ipv4([192, 168, 48, 1]), .ipv4([10, 0, 0, 1]), .ipv4([223, 255, 255, 255]),
        .ipv6(ipv6([0x26, 6], [1])), .ipv6(ipv6([], [255, 255, 1, 1, 1, 1])),
        .name("example.com"), .name("local.example"), .name("localhost.example"), .name("8.8.8.8"),
    ]
    for host in local { expect(host.isLocal(subnets: wifi), true, "\(host)") }
    for host in remote { expect(host.isLocal(subnets: wifi), false, "\(host)") }
    expect(Destination.Host.name("8.8.8.8").normalized, .ipv4([8, 8, 8, 8]))
    expect(Destination.Host.name("example.com").normalized, .name("example.com"))
}

func testWelcome() {
    let link = [Subnet(address: [172, 20, 10, 1], mask: [255, 255, 255, 240])]
    let (tablet, stranger, cable): ([UInt8], [UInt8], [UInt8]) = ([172, 20, 10, 2], [172, 20, 10, 17], [127, 0, 0, 1])
    func welcomed(_ entrance: Entrance, in subnets: [Subnet]) -> [Bool] {
        [tablet, stranger, cable, [127, 9, 9, 9], [128, 0, 0, 1], nil].map { entrance.welcomes($0, in: subnets) }
    }
    expect(welcomed(.wifi, in: link), [true, false, false, false, false, false])
    expect(welcomed(.wifi, in: []), [false, false, false, false, false, false])
    expect(welcomed(.wifiAndTethering, in: link), [true, false, true, true, false, false])
    expect(welcomed(.wifiAndTethering, in: []), [false, false, true, true, false, false])
    expect(welcomed(.anywhere, in: []), [true, true, true, true, true, true])
}

// MARK: 나머지

func testPairingCode() {
    for _ in 0..<2000 { expect(PairingCode.isValid(PairingCode.generate()), true) }
    expect(PairingCode.isValid("000000"), true)
    for bad in ["", "12345", "1234567", "12345a", "12 456", "-12345", "１２３４５６", "١٢٣٤٥٦"] {
        expect(PairingCode.isValid(bad), false, bad)
    }
}

func testTraffic() {
    let traffic = Traffic()
    let start = ContinuousClock.now
    traffic.count(500, .up)
    traffic.measureSpeed(at: start)
    expect([traffic.upPerSecond, traffic.downPerSecond], [0, 0], "nothing to compare yet")
    traffic.count(1000, .up)
    traffic.count(6000, .down)
    traffic.measureSpeed(at: start + .seconds(2))
    expect([traffic.upPerSecond, traffic.downPerSecond], [500, 3000])
    traffic.measureSpeed(at: start + .seconds(3))
    expect([traffic.up, traffic.down, traffic.upPerSecond, traffic.downPerSecond], [1500, 6000, 0, 0])

    let texts = [0: "0B", 999: "999B", 1000: "1.0KB", 1234: "1.2KB", 99_940: "99.9KB", 99_960: "100KB",
                 999_400: "999KB", 999_600: "1.0MB", 12_345_678: "12.3MB", 5_000_000_000: "5.0GB"]
    for (bytes, text) in texts { expect(Traffic.text(bytes: bytes), text) }
}

func testLaunchOptions() {
    expect(LaunchOptions([]).autostart, false)
    let all = LaunchOptions(["-autostart", "-egress", "any", "-port", "1234", "-code", "012345"])
    expect([all.autostart, all.anyEgress], [true, true])
    expect(all.port, 1234)
    expect(all.code, "012345")
    expect(all.rejected, [])
    expect(LaunchOptions(["--port", "0", "--egress", "cellular"]).port, 0)
    expect(LaunchOptions(["-tethering"]).tethering, true)
    expect(all.tethering, false)
    let check = LaunchOptions(["--check", "--cellular", "en0"])
    expect(check.check, true)
    expect(check.cellularAlias, "en0")
    expect(LaunchOptions(["-link", "bridge100"]).linkAlias, "bridge100")
    expect(LaunchOptions(["-cellular"]).rejected, ["-cellular"])
    expect(LaunchOptions(["-link"]).rejected, ["-link"])
    let bad = LaunchOptions(["-NSDoubleLocalizedStrings", "YES", "-port", "70000", "-code", "12", "-egress", "wifi", "-port"])
    expect(bad.rejected, ["-NSDoubleLocalizedStrings", "YES", "-port", "-code", "-egress", "-port"])
    expect(bad.anyEgress, false)
    let link = "hiddenlink://tab?k=" + String(repeating: "A", count: 86)
    expect(LaunchOptions(["-tablet", link, "-window"]).tablet?.text, link)
    expect(LaunchOptions(["-tablet", link, "-window"]).window, true)
    expect(LaunchOptions(["-tablet", "hiddenlink://tab?k=AAAA"]).rejected, ["-tablet"])
    expect(LaunchOptions(["-tablet"]).rejected, ["-tablet"])
    expect(LaunchOptions(["-photo", "/tmp/tab.png"]).photo, "/tmp/tab.png")
    expect(LaunchOptions(["-photo"]).rejected, ["-photo"])
}

// MARK: 에어드롭 통로

func testPairedTablet() {
    let pin = Data((0..<32).map { UInt8($0) }), secret = Data((0..<32).map { 255 - UInt8($0) })
    let text = "hiddenlink://tab?k=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh___v38-_r5-Pf29fTz8vHw7-7t7Ovq6ejn5uXk4-Lh4A"
    let tablet = PairedTablet(text)
    expect(tablet?.pin, pin)
    expect(tablet?.secret, secret)
    expect(tablet?.text, text)
    let key = text.dropFirst("hiddenlink://tab?k=".count)
    let wrong = ["", "hiddenlink://tab", "hiddenlink://tab?k=", "hiddenlink://tab?k=\(key.dropLast())", "hiddenlink://tab?k=\(key)A",
                 "hiddenlink://tab?k=\(key)==", "hiddenlink://tab?k=\(key)&x=1", "hiddenlink://tab?x=1&k=\(key)", "Hiddenlink://tab?k=\(key)",
                 "hiddenlink://pad?k=\(key)", "https://tab?k=\(key)", " \(text)", "\(text)\n", String(key),
                 // 같은 바이트로 읽히더라도 탭 앱이 적는 꼴이 아니면 받지 않는다.
                 text.replacingOccurrences(of: "_", with: "/").replacingOccurrences(of: "-", with: "+"), "hiddenlink://tab?k=\(key.dropLast())B",
                 "hiddenlink://tab?k=\(key.prefix(40)) \(key.dropFirst(40))"]
    for link in wrong { expect(PairedTablet(link), nil, link) }
}

/// 시계와 통로와 탭을 흉내 내서 계획대로 걸어 본다.
struct FakeAir {
    enum Answer { case open, refuse, silence, stranger, hangUp }

    var plan: DialPlan<String>
    var now = ContinuousClock.now
    /// 이름이나 주소로 걸었을 때의 답.
    var answers: [String: Answer] = [:]
    /// 이름으로 건 연결이 닿는 주소.
    var address: String? = "주소"
    var dialed: [String] = []
    private var events: [(time: ContinuousClock.Instant, happen: (inout FakeAir) -> Void)] = []
    private var lastTick: ContinuousClock.Instant
    /// 걸기로 했거나 이어져 있는, 버리지 않은 연결.
    private var connections: Set<Int> = []

    init() {
        plan = DialPlan(at: now)
        lastTick = now
    }

    var dialing: Int { plan.calls.values.filter { $0.readyAt == nil }.count }

    mutating func act() {
        let (dials, drops) = plan.next(at: now)
        for id in drops { expect(connections.remove(id) != nil, true, "모르는 연결을 버림") }
        for (id, place) in dials {
            expect(connections.insert(id).inserted, true, "번호를 다시 씀")
            dialed.append(place)
            answer(id, at: place)
        }
        expect(connections, Set(plan.calls.keys), "잊은 연결")
        if dialing > 24 { expect(dialing, 24, "한꺼번에 거는 연결이 너무 많음") }
    }

    private mutating func answer(_ id: Int, at place: String) {
        let time = now + .milliseconds(Int.random(in: 20...200))
        events.append((time, { air in
            switch air.answers[place] ?? .silence {
            case .silence: break
            case .refuse: air.end(id, .broken("거절됨"))
            case .stranger: air.end(id, .stranger)
            case .open: air.plan.callIsReady(id, at: air.address, over: "awdl0", now: air.now)
            case .hangUp:
                air.plan.callIsReady(id, at: air.address, over: "awdl0", now: air.now)
                air.events.append((time + .milliseconds(50), { $0.end(id, .closed) }))
            }
        }))
    }

    mutating func end(_ id: Int, _ ending: CallEnding) {
        if connections.remove(id) != nil { plan.callDidEnd(id, ending, now: now) }
    }

    /// 탭이 여분을 새것부터 쓴다.
    mutating func use(_ count: Int) {
        for id in plan.calls.filter({ $0.value.readyAt != nil }).keys.sorted().suffix(count) where connections.remove(id) != nil {
            plan.callWasUsed(id)
            act()
        }
    }

    mutating func loseAll(_ ending: CallEnding = .closed) {
        for (id, call) in plan.calls where call.readyAt != nil {
            end(id, ending)
            act()
        }
    }

    mutating func run(_ seconds: Double, isInUse: Bool = false) {
        let end = now + .milliseconds(Int(seconds * 1000))
        act()
        while now < end {
            now += .milliseconds(10)
            let due = events.filter { $0.time <= now }
            events.removeAll { $0.time <= now }
            for event in due {
                event.happen(&self)
                act()
            }
            if now - lastTick >= .seconds(1) {
                lastTick = now
                plan.tick(at: now, isInUse: isInUse)
            }
            act()
        }
    }
}

func testDialPlan() {
    // 처음에는 이름으로 하나만 걸고, 탭이 맞는지 보고 나서 채운다. 주소로도 하나를 걸어 본다.
    var air = FakeAir()
    air.answers = ["이름": .open, "주소": .open]
    air.run(1)
    expect(air.dialed, [])
    expect(air.plan.state, .searching)
    expect(air.plan.see(["이름"]), true)
    expect(air.plan.see(["이름"]), false)
    expect(air.plan.state, .connecting)
    air.run(1)
    expect(air.dialed, ["이름"])
    expect(air.plan.state, .connecting)
    air.run(3)
    expect(air.dialed, Array(repeating: "이름", count: 23) + ["주소"])
    expect(air.plan.spares, 24)
    expect(air.plan.state, .open)

    // 주소로도 되는 것을 보았으면 그때부터는 주소로 건다. 탭이 쓴 만큼 바로 채운다. 이름이 사라져도 된다.
    air.run(3)
    air.dialed = []
    air.use(10)
    expect(air.dialed.count, 10)
    air.plan.see([])
    air.use(14)
    expect(air.plan.spares, 0)
    expect(air.plan.state, .open)
    air.run(0.5)
    expect(air.dialed, Array(repeating: "주소", count: 24))
    expect(air.plan.spares, 24)

    // 탭이 바로 쓰기 시작하면 지켜볼 것 없이 채운다.
    var quick = FakeAir()
    quick.answers = air.answers
    quick.plan.see(["이름"])
    quick.run(0.3)
    quick.use(1)
    expect(quick.dialed.count, 25)

    // 쓸 수 없게 된 여분은 세지 않는다. 이어지기 전에 그랬던 것은 상관없다.
    for id in quick.plan.calls.keys { quick.plan.calls[id]?.isViable = false }
    quick.run(0.5)
    expect(quick.plan.spares, 24)
    for id in quick.plan.calls.keys { quick.plan.calls[id]?.isViable = false }
    expect(quick.plan.spares, 0)
    expect(quick.plan.state, .connecting)
    quick.run(0.5)
    expect(quick.plan.spares, 24)
    // 이어지는 것마다 쓸 수 없다고 해도 끝없이 걸지 않는다.
    quick.dialed = []
    for _ in 0..<100 {
        for id in quick.plan.calls.keys { quick.plan.calls[id]?.isViable = false }
        quick.run(0.2)
    }
    expect(quick.plan.calls.count, 48)
    expect(quick.dialed, [])

    // 다 끊기면 한꺼번에 몰아 걸지 않고 하나씩, 점점 드물게 걸어 본다.
    air.answers = ["이름": .refuse, "주소": .refuse]
    air.dialed = []
    air.loseAll()
    expect(air.plan.state, .connecting)
    expect(air.dialed, [])
    air.run(20)
    expect((6...9).contains(air.dialed.count), true, "\(air.dialed.count)번 걸었음")
    // 다시 받아 주면 4초 남짓 안에 이어진다.
    air.answers = ["이름": .open, "주소": .open]
    air.run(8)
    expect(air.plan.spares, 24)

    // 이름도 연결도 없으면 2분 뒤에는 옛 주소도 버리고 이름을 기다린다. 새 이름은 바로 걸어 본다.
    air.answers = [:]
    air.loseAll()
    air.run(119)
    expect(air.plan.state, .connecting)
    air.run(10)
    expect(air.plan.state, .searching)
    air.dialed = []
    air.run(60)
    expect(air.dialed, [])
    air.answers = ["새 이름": .open, "새 주소": .open]
    air.address = "새 주소"
    air.plan.see(["새 이름"])
    air.act()
    expect(air.dialed, ["새 이름"])
    air.run(4)
    expect(air.plan.spares, 24)

    // 이름이 한꺼번에 아무리 많이 보여도 그만큼 걸지는 않는다.
    var crowd = FakeAir()
    crowd.plan.see(Set((0..<500).map { "이름 \($0)" }))
    crowd.act()
    expect(crowd.dialing, 24)
}

/// 끊긴 뒤에도 한동안은 이어져 있다고 나올 수 있다. 정말 그런지는 확인한 횟수가 늘었는지로 안다.
func testProofs() {
    var air = FakeAir()
    air.answers = ["이름": .open, "주소": .open]
    air.plan.see(["이름"])
    air.run(1)
    expect(air.plan.proofs, 0, "아직 지켜보는 중")
    air.run(3)
    expect(air.plan.proofs, 24)
    // 통로가 말없이 사라졌다. 새로 거는 것은 되지 않는데 여분은 아직 멀쩡해 보인다.
    air.answers = [:]
    air.run(30)
    expect(air.plan.state, .open)
    expect(air.plan.proofs, 24)
    // 탭이 새 이름으로 돌아오면 열린 채로 있었는데도 는다.
    air.answers = ["새 이름": .open, "새 주소": .open]
    air.address = "새 주소"
    air.plan.see(["새 이름"])
    air.run(4)
    expect(air.plan.state, .open)
    expect(air.plan.proofs > 24, true)
    expect(air.plan.takeLine(at: air.now)?.hasPrefix("탭이 새 이름으로 옮김 1번, 접속됨 48번(") ?? false, true)
    // 처음부터 다시 해도 줄어들지 않는다.
    let proofs = air.plan.proofs
    air.plan.restart(at: air.now, withSameTablet: false)
    expect(air.plan.proofs, proofs)
}

/// 쓸 수 없게 된 여분마저 끊겨서 남은 것이 하나도 없으면 이어져 있다고 하지 않는다.
func testLastUnusableSpare() {
    var air = FakeAir()
    air.answers = ["이름": .open, "주소": .open]
    air.plan.see(["이름"])
    air.run(5)
    air.answers = [:]
    for id in air.plan.calls.keys { air.plan.calls[id]?.isViable = false }
    air.act()
    expect(air.plan.state, .connecting)
    air.loseAll(.broken("길이 없음"))
    expect(air.plan.state, .connecting)
}

func testDialPlanWithoutAddress() {
    // 주소로 걸 수 없는 통로라면 이름으로 채운다. 그것을 알아보는 동안에도 여분은 넉넉하다.
    var air = FakeAir()
    air.answers = ["이름": .open]
    air.plan.see(["이름"])
    air.run(4)
    expect(air.plan.spares, 23)
    air.run(7)
    expect(air.plan.spares, 24)
    expect(air.plan.state, .open)
    air.dialed = []
    air.use(24)
    air.run(1)
    expect(air.dialed, Array(repeating: "이름", count: 24))
    expect(air.plan.spares, 24)
    // 같은 이름의 주소가 다르게 보여도 탭이 옮긴 것이 아니다. 이어 둔 것을 버리지 않는다.
    air.dialed = []
    for number in 1...10 {
        air.address = "주소 \(number)"
        air.use(5)
        air.run(1)
        expect(air.plan.spares, 24)
    }
    expect(air.dialed.count, 50)
    // 보이던 이름이 사라지면 그 이름으로 계속 걸어 본다.
    air.dialed = []
    air.plan.see([])
    air.use(24)
    air.run(1)
    expect(air.plan.spares, 24)
    expect(Set(air.dialed), ["이름"])
    // 이름으로 걸 수 없게 되면 다시 주소로 건다.
    air.answers = ["주소": .open]
    air.use(24)
    air.run(20)
    expect(air.plan.spares, 24)
    expect(air.dialed.last, "주소")

    // 주소를 알 수 없으면 이름이 사라진 뒤에는 걸 곳이 없다.
    var hidden = FakeAir()
    hidden.address = nil
    hidden.answers = ["이름": .open]
    hidden.plan.see(["이름"])
    hidden.run(4)
    expect(hidden.plan.spares, 24)
    hidden.plan.see([])
    expect(hidden.plan.state, .open)
    hidden.use(24)
    expect(hidden.plan.state, .searching)
}

func testDialPlanMoves() {
    // 탭의 포트가 바뀌었다. 새 이름은 앞의 것이 하나도 되지 않아도, 걸 자리가 없어도 바로 건다. 옛 주소로 이어 둔 것은 버린다.
    var air = FakeAir()
    air.answers = ["이름": .open, "주소": .open]
    air.plan.see(["이름"])
    air.run(5)
    air.answers = [:]
    air.use(24)
    expect(air.dialing, 24)
    air.answers = ["둘째 이름": .open, "둘째 주소": .open]
    air.address = "둘째 주소"
    air.plan.see(["이름", "둘째 이름"])
    air.act()
    expect(air.dialed.last, "둘째 이름")
    expect(air.dialing, 24)
    air.run(4)
    expect(air.plan.spares, 24)
    expect(Set(air.plan.calls.values.compactMap(\.address)), ["둘째 주소"])

    // 옛 이름으로 이은 것을 지켜보는 동안 탭이 옮겼다. 그것이 맞는 것으로 보이더라도 새 이름에 걸던 것은 놓아둔다. 새 이름도 지켜보고 나서 옮긴다.
    var hasty = FakeAir()
    hasty.answers = ["이름": .open]
    hasty.plan.see(["이름"])
    hasty.run(2.98)
    hasty.answers = ["둘째 이름": .open, "둘째 주소": .open]
    hasty.address = "둘째 주소"
    hasty.plan.see(["이름", "둘째 이름"])
    hasty.run(4)
    expect(hasty.plan.spares, 24)
    expect(Set(hasty.plan.calls.values.map(\.name)), ["둘째 이름"])

    // 앱이 멈췄다 깨어나면 다 버리고 옛 주소부터 걸어 본다. 이름은 새로 찾는다.
    air.dialed = []
    let ids = air.plan.calls.keys.max() ?? 0
    var fresh = FakeAir()
    fresh.answers = air.answers
    fresh.plan = air.plan
    fresh.plan.restart(at: fresh.now, withSameTablet: true)
    expect(fresh.plan.calls.count, 0)
    fresh.act()
    expect(fresh.dialed, ["둘째 주소"])
    expect(fresh.plan.calls.keys.allSatisfy { $0 > ids }, true)
    fresh.run(4)
    expect(fresh.plan.spares, 24)
    // 다른 탭으로 바꾸면 주소도 잊는다.
    fresh.plan.restart(at: fresh.now, withSameTablet: false)
    expect(fresh.plan.state, .searching)
    expect(fresh.plan.next(at: fresh.now).dials.count, 0)
}

func testDialPlanWithWrongTablet() {
    // 열쇠가 다른 탭은 다시 걸지 않는다. 우리 탭이 나타나면 바로 건다.
    var air = FakeAir()
    air.answers = ["남의 이름": .stranger, "이름": .open, "주소": .open]
    air.plan.see(["남의 이름"])
    air.run(60)
    expect(air.dialed, ["남의 이름"])
    expect(air.plan.state, .refused)
    air.plan.see(["남의 이름", "이름"])
    expect(air.plan.state, .connecting)
    air.run(4)
    expect(air.plan.state, .open)
    expect(air.dialed.filter { $0 == "남의 이름" }.count, 1)
    air.plan.see([])
    expect(air.plan.state, .open)

    // 되던 주소에 남이 들어왔으면 그 주소를 잊는다. 그 뒤로는 보이는 이름들에 번갈아 건다.
    air.answers = ["주소": .stranger]
    air.loseAll()
    air.run(2)
    expect(air.plan.state, .searching)
    air.plan.see(["셋째 이름"])
    air.plan.see(["셋째 이름", "넷째 이름"])
    air.run(10)
    air.answers = ["셋째 이름": .open]
    air.run(20)
    expect(air.plan.state, .open)

    // 비밀값을 보내자마자 끊는 탭은 우리를 모르는 것이다. 세 번 보고 알리고, 그 뒤로는 드물게 건다.
    var shut = FakeAir()
    shut.answers = ["이름": .hangUp, "주소": .hangUp]
    shut.plan.see(["이름"])
    shut.run(2.5)
    expect(shut.plan.state, .refused)
    expect(shut.dialed.count, 3)
    shut.run(300)
    expect((12...14).contains(shut.dialed.count), true, "\(shut.dialed.count)번 걸었음")
    expect(shut.plan.state, .refused)
    // 탭이 받아 주기 시작하면 다음에 걸 때 이어진다.
    shut.answers = ["이름": .open, "주소": .open]
    shut.run(34)
    expect(shut.plan.state, .open)
    expect(shut.plan.spares, 24)

    // 드물게 거는 것은 우리를 모르는 탭뿐이다. 옛 주소가 거절했다고 또 30초를 기다리지는 않는다.
    shut.loseAll()
    shut.answers = ["새 이름": .hangUp, "주소": .refuse]
    shut.address = "새 주소"
    shut.plan.see(["새 이름"])
    shut.run(10)
    expect(shut.plan.state, .refused)
    shut.answers = ["새 이름": .open, "새 주소": .open, "주소": .refuse]
    shut.run(36)
    expect(shut.plan.spares, 24)
}

/// 무슨 일이 어떤 차례로 일어나도, 탭이 받아 주기 시작하면 곧 여분이 다 찬다.
func testDialPlanAtRandom() {
    for _ in 0..<150 {
        var air = FakeAir()
        for step in 0..<Int.random(in: 1...12) {
            let answers: [FakeAir.Answer] = [.open, .open, .refuse, .silence, .stranger, .hangUp]
            switch Int.random(in: 0..<7) {
            case 0:
                let address = "주소 \(Int.random(in: 0...step))"
                air.address = address
                air.answers["이름 \(step)"] = answers.randomElement()
                air.answers[address] = answers.randomElement()
                air.plan.see(["이름 \(step)"])
            case 1: air.plan.see([])
            case 2: air.use(Int.random(in: 1...30))
            case 3: air.loseAll(.broken("답이 없음"))
            case 4: for id in air.plan.calls.keys where Bool.random() { air.plan.calls[id]?.isViable = false }
            case 5: air.answers = air.answers.mapValues { _ in answers.randomElement() ?? .open }
            default: break
            }
            air.run(Double.random(in: 0...10), isInUse: Bool.random())
        }
        air.loseAll()
        air.address = "우리 주소"
        air.answers = ["우리 이름": .open, "우리 주소": .open]
        air.plan.see(["우리 이름"])
        air.run(4)
        expect(air.plan.state, .open)
        expect(air.plan.spares, 24)
    }
}

func testDialTally() {
    let start = ContinuousClock.now
    var tally = DialTally()
    expect(tally.takeLine(at: start, spares: 0, unusable: 0), nil)
    tally.countReady(byName: true, after: .milliseconds(1500), over: "awdl0")
    tally.countReady(byName: false, after: .milliseconds(100), over: "awdl0")
    tally.used = 3
    expect(tally.isDue(at: start), true)
    expect(tally.takeLine(at: start, spares: 21, unusable: 0),
           "접속됨 2번(이름으로 1, 주소로 1, 평균 0.80초, 최대 1.50초, awdl0), 탭이 쓴 것 3개, 지금 여분 21개")
    expect(tally.takeLine(at: start, spares: 21, unusable: 0), nil)
    tally.used = 1
    expect(tally.isDue(at: start + .seconds(59)), false)
    expect(tally.isDue(at: start + .seconds(60)), true)
    tally.countFailed(byName: false, because: .broken("시간 초과"), afterHello: false)
    tally.countFailed(byName: false, because: .broken("시간 초과"), afterHello: false)
    tally.countFailed(byName: true, because: .closed, afterHello: true)
    tally.countFailed(byName: true, because: .stranger, afterHello: false)
    tally.countLost(because: .broken("답이 없음"))
    expect(tally.isDue(at: start + .seconds(9)), false)
    expect(tally.isDue(at: start + .seconds(10)), true)
    expect(tally.takeLine(at: start + .seconds(10), spares: 0, unusable: 20),
           "접속 안 됨 4번(이름으로 비밀값을 보내자 탭이 닫음 1, 이름으로 열쇠가 다름 1, 주소로 시간 초과 2), 끊긴 여분 1번(답이 없음 1), 탭이 쓴 것 1개, 지금 여분 0개와 쓸 수 없게 된 것 20개")
}

func testTrialLog() {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("hiddenlink-trial-\(UInt32.random(in: 0...UInt32.max)).log")
    defer { try? FileManager.default.removeItem(at: file) }
    let log = TrialLog(file: file)
    expect(log.exists, false)
    expect(log.text, "")
    log.add("첫 줄")
    expect(log.exists, true)
    // 앱을 다시 열어도 이어서 적는다.
    TrialLog(file: file).add("둘째 줄")
    let lines = log.text.split(separator: "\n")
    expect(lines.map { String($0.dropFirst(9)) }, ["첫 줄", "둘째 줄"])
    expect(lines.allSatisfy { $0.prefix(9).filter { $0 == ":" }.count == 2 }, true)
    // 너무 길어지면 첫머리와 가장 새로운 절반만 남긴다. 줄의 가운데를 자르지 않는다.
    let long = String(repeating: "가나다 ", count: 100)
    for number in 1...600 {
        log.add("\(number) \(long)")
        if log.text.utf8.count > TrialLog.limit { expect(log.text.utf8.count, TrialLog.limit) }
    }
    let rest = log.text.split(separator: "\n")
    let gap = rest.firstIndex { $0.hasPrefix("……") } ?? 0
    let numbers = (Array(rest[2..<gap]) + rest[(gap + 1)...]).map { line in
        expect(line.hasSuffix(" " + long), true)
        return Int(line.dropFirst(9).prefix { $0 != " " }) ?? 0
    }
    let (head, tail) = (numbers.prefix(gap - 2), numbers.dropFirst(gap - 2))
    expect(rest[0].dropFirst(9), "첫 줄")
    expect(Array(head), Array(1...head.count))
    expect(head.count > 15, true)
    expect(Array(tail), Array((601 - tail.count)...600))
    expect(tail.count > 70, true)
}

func testTrialWatch() {
    let start = ContinuousClock.now
    var watch = TrialWatch()
    var status = ServerStatus()
    (status.airDrop, status.up, status.down) = (.searching, 500, 500)
    expect(watch.see(status, at: start), ["에어드롭 통로: 탭을 찾는 중", "셀룰러: 없음", "VPN: 꺼짐", "Wi-Fi: 연결 안 됨"])
    expect(watch.see(status, at: start), [])
    expect(watch.minuteDidPass(), nil)
    (status.airDrop, status.tablet, status.way, status.cellular) = (.open, .connected, .airDrop, .available)
    expect(watch.see(status, at: start), ["에어드롭 통로: 이어짐", "탭이 연결됨, 에어드롭 통로로", "셀룰러: 사용 가능"])
    (status.up, status.down, status.upPerSecond, status.downPerSecond) = (1500, 3_000_500, 1000, 2_000_000)
    expect(watch.see(status, at: start), [])
    (status.down, status.upPerSecond, status.downPerSecond) = (4_000_500, 0, 1_000_000)
    expect(watch.see(status, at: start), [])
    expect(watch.minuteDidPass(), "1분 동안 탭이 받은 양 4.0MB, 보낸 양 1.0KB, 가장 빠를 때 받기 2.0MB/초, 보내기 1.0KB/초")
    expect(watch.minuteDidPass(), nil)
    (status.airDrop, status.tablet, status.way, status.hasVpn, status.linkAddress) = (.searching, .absent, nil, true, "192.168.0.5")
    expect(watch.see(status, at: start + .seconds(61)),
           ["에어드롭 통로: 탭을 찾는 중", "탭과 끊김, 61초 동안 이어져 있었음", "VPN: 켜짐", "Wi-Fi: 연결됨"])
}

func testStatusText() {
    var status = ServerStatus()
    expect(status.summary.mood, .off)
    for listener: ServerStatus.Listener in [.noLink, .noAddress, .failed(.EADDRINUSE), .failed(.EPERM), .failed(nil)] {
        status.listener = listener
        expect(status.summary.mood, .problem, "\(listener)")
    }
    status.listener = .noLink
    expect(status.summary.title, "탭의 Wi-Fi에 연결되어 있지 않습니다")
    expect(status.linkText, "연결 안 됨")
    status.listener = .open
    expect(status.summary.title, "셀룰러 인터넷이 없습니다")
    let advice = status.summary.advice
    status.hasVpn = true
    expect(status.summary.title, "셀룰러 인터넷이 없습니다")
    expect(status.summary.advice == advice, false)
    status.cellular = .detour
    expect(status.summary.mood, .waiting)
    status.cellular = .silent
    expect(status.summary.title, "셀룰러에서 아무 답이 없습니다")
    status.cellular = .denied
    expect(status.summary.title, "이 앱의 셀룰러 사용이 꺼져 있습니다")
    status.cellular = .available
    expect(status.summary.title, "탭을 기다리고 있습니다")
    status.acceptsTethering = true
    expect(status.summary.title, "케이블로 연결할 탭을 기다리고 있습니다")
    expect(status.summary.mood, .waiting)
    expect(status.linkText, "없음, 케이블로만 받음")
    status.linkAddress = "172.20.10.1"
    expect(status.summary.title, "탭을 기다리고 있습니다")
    expect(status.summary.mood, .waiting)
    expect(status.summary.advice.contains("케이블"), true)
    expect(status.linkText, "172.20.10.1")
    status.acceptsTethering = false
    expect(status.summary.title, "탭을 기다리고 있습니다")
    expect(status.summary.advice.contains("케이블"), false)
    status.tablet = .withoutCode
    expect(status.summary.title, "탭을 찾았습니다")
    for tablet in [ServerStatus.Tablet.wrongCode, .tooManyWrongCodes] {
        status.tablet = tablet
        expect(status.summary.mood, .problem)
    }
    status.tablet = .connected
    expect(status.summary.mood, .good)
    status.upPerSecond = 1200
    status.downPerSecond = 3_400_000
    expect(status.speedText, "받기 3.4MB/초, 보내기 1.2KB/초")
}

func testAirDropText() {
    // 에어드롭 통로로 이을 때는 Wi-Fi가 없는 것이 문제가 아니다.
    var status = ServerStatus()
    status.cellular = .available
    let titles: [(ServerStatus.AirDrop, StatusSummary.Mood, String)] = [
        (.searching, .waiting, "탭을 찾고 있습니다"), (.connecting, .waiting, "탭에 접속하고 있습니다"), (.open, .waiting, "탭에 접속했습니다"),
        (.refused, .problem, "짝을 지은 탭이 아닙니다"), (.denied, .problem, "로컬 네트워크를 쓸 수 없습니다"),
    ]
    for listener: ServerStatus.Listener in [.noLink, .noAddress, .opening, .open, .failed(nil)] {
        status.listener = listener
        for (airDrop, mood, title) in titles {
            status.airDrop = airDrop
            expect(status.summary.mood, mood)
            expect(status.summary.title, title)
        }
    }
    // 짝을 지은 뒤 다시 Wi-Fi로 이으려는 사람도 이 말을 본다.
    (status.listener, status.airDrop) = (.noLink, .searching)
    expect(status.summary.advice.contains("‘에어드롭 통로로 연결’을 꺼 주세요"), true)
    (status.listener, status.airDrop, status.tablet, status.way) = (.noLink, .open, .connected, .airDrop)
    expect(status.summary.mood, .good)
    expect(status.summary.advice.contains("에어드롭 창 열기"), true)
    // Wi-Fi로 들어온 탭에게는 전과 같은 말을 한다.
    status.way = .network
    expect(status.summary.advice.contains("에어드롭"), false)
    status.tablet = .withoutCode
    expect(status.summary.title, "탭을 찾았습니다")
    // 셀룰러가 없으면 그것부터 말한다.
    status.cellular = .denied
    expect(status.summary.title, "이 앱의 셀룰러 사용이 꺼져 있습니다")
}

func testTabletWatch() {
    func lost(_ steps: [(tablet: ServerStatus.Tablet, isOnCable: Bool, address: String?)]) -> [Bool] {
        var watch = TabletWatch()
        return steps.map { step in
            var status = ServerStatus()
            status.tablet = step.tablet
            if step.tablet == .connected { status.way = step.isOnCable ? .cable : .network }
            status.linkAddress = step.address
            watch.see(status)
            return watch.lost == .network
        }
    }
    let home = "192.168.0.5", tab = "192.168.49.50"
    // Wi-Fi가 끊기거나 다른 Wi-Fi로 옮겨 가면 끊긴 것이고, 돌아오면 아니다.
    expect(lost([(.absent, false, tab), (.connected, false, tab), (.absent, false, nil), (.absent, false, home),
                 (.absent, false, tab)]), [false, false, true, true, false])
    // 연결된 적이 없는 탭은 끊길 수도 없다.
    expect(lost([(.absent, false, tab), (.withoutCode, false, tab), (.absent, false, nil)]), [false, false, false])
    // 케이블로 온 탭은 주소가 생기거나 바뀌거나 사라져도 그대로다.
    expect(lost([(.connected, true, nil), (.connected, true, home), (.connected, true, tab), (.connected, true, nil),
                 (.absent, false, nil)]), [false, false, false, false, false])
    expect(lost([(.connected, true, home), (.absent, false, nil)]), [false, false])
    // 케이블로도 이어져 있으면 Wi-Fi가 끊겨도 알릴 일이 아니다. 다시 Wi-Fi로 이어졌다가 끊기면 알린다.
    expect(lost([(.connected, false, tab), (.connected, true, nil), (.connected, false, tab), (.absent, false, nil)]),
           [false, false, false, true])

    func lostOverAir(_ steps: [(way: TabletWay?, airDrop: ServerStatus.AirDrop)]) -> [TabletWay?] {
        var watch = TabletWatch()
        return steps.map { step in
            var status = ServerStatus()
            status.tablet = step.way == nil ? .absent : .connected
            (status.way, status.airDrop, status.linkAddress) = (step.way, step.airDrop, home)
            watch.see(status)
            return watch.lost
        }
    }
    // 여분의 연결이 남아 있으면 탭이 한동안 쓰지 않아도 끊긴 것이 아니다.
    expect(lostOverAir([(nil, .connecting), (nil, .open), (.airDrop, .open), (nil, .open), (nil, .connecting),
                        (nil, .searching), (nil, .open), (.airDrop, .open)]),
           [nil, nil, nil, nil, .airDrop, .airDrop, nil, nil])
    // 사용자가 끈 것은 알리지 않는다. 껐다 다시 켜도 전에 이어져 있던 탭은 잊는다.
    expect(lostOverAir([(.airDrop, .open), (nil, .off), (nil, .searching)]), [nil, nil, nil])
    // 다른 길로 옮겨 왔으면 그 길을 본다.
    expect(lostOverAir([(.airDrop, .open), (.cable, .searching), (nil, .searching)]), [nil, nil, nil])
    expect(lostOverAir([(.airDrop, .open), (nil, .denied), (.network, .denied)]), [nil, .airDrop, nil])
}

func testSilence() {
    let wav = Silence.wav
    let header = join(text("RIFF"), bytes(0xa4, 0x3e, 0, 0), text("WAVE"),
                      text("fmt "), bytes(16, 0, 0, 0, 1, 0, 1, 0, 0x40, 0x1f, 0, 0, 0x80, 0x3e, 0, 0, 2, 0, 16, 0),
                      text("data"), bytes(0x80, 0x3e, 0, 0))
    expect(Data(wav.prefix(44)), header)
    expect(Data(wav.dropFirst(44)), Data(count: 16000))
}

testHandshake()
testCodeGuard()
testReplies()
testFrames()
testUot()
testDestinations()
testWelcome()
testPairingCode()
testTraffic()
testLaunchOptions()
testPairedTablet()
testDialPlan()
testProofs()
testLastUnusableSpare()
testDialPlanWithoutAddress()
testDialPlanMoves()
testDialPlanWithWrongTablet()
testDialPlanAtRandom()
testDialTally()
testTrialLog()
testTrialWatch()
testStatusText()
testAirDropText()
testTabletWatch()
testSilence()
print("\(checks) checks, \(failures) failures")
exit(failures == 0 ? 0 : 1)
