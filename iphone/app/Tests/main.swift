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

func testTabletWatch() {
    func lost(_ steps: [(tablet: ServerStatus.Tablet, isOnCable: Bool, address: String?)]) -> [Bool] {
        var watch = TabletWatch()
        return steps.map { step in
            var status = ServerStatus()
            status.tablet = step.tablet
            status.isOnCable = step.isOnCable
            status.linkAddress = step.address
            watch.see(status)
            return watch.isLost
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
testStatusText()
testTabletWatch()
testSilence()
print("\(checks) checks, \(failures) failures")
exit(failures == 0 ? 0 : 1)
