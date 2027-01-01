import Foundation
#if canImport(CoreGraphics)
// macOS에서는 CGPoint끼리 견주는 것이 여기에 있다.
import CoreGraphics
#endif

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
    expect(codes.judge(code(0), from: stranger, at: start), .refused, "a code known to be wrong")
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

// MARK: 통신사의 주소 변환

func testNat64() {
    let google: [UInt8] = [8, 8, 4, 4]
    expect(Nat64.wellKnown.translate(google), ipv6([0, 0x64, 0xff, 0x9b], google))
    // RFC 6052 2.4절의 예: 192.0.2.33을 대역의 길이마다 적은 것.
    let address: [UInt8] = [192, 0, 2, 33]
    let examples: [[UInt8]] = [
        ipv6([0x20, 0x01, 0x0d, 0xb8, 192, 0, 2, 33]),
        ipv6([0x20, 0x01, 0x0d, 0xb8, 0x01, 192, 0, 2, 0, 33]),
        ipv6([0x20, 0x01, 0x0d, 0xb8, 0x01, 0x22, 192, 0, 0, 2, 33]),
        ipv6([0x20, 0x01, 0x0d, 0xb8, 0x01, 0x22, 0x03, 192, 0, 0, 2, 33]),
        ipv6([0x20, 0x01, 0x0d, 0xb8, 0x01, 0x22, 0x03, 0x44, 0, 192, 0, 2, 33]),
        ipv6([0x20, 0x01, 0x0d, 0xb8, 0x01, 0x22, 0x03, 0x44], address),
    ]
    let others: [[UInt8]] = [
        ipv6([0x20, 0x01, 0x0d, 0xb8, 8, 8, 4, 4]),
        ipv6([0x20, 0x01, 0x0d, 0xb8, 0x01, 8, 8, 4, 0, 4]),
        ipv6([0x20, 0x01, 0x0d, 0xb8, 0x01, 0x22, 8, 8, 0, 4, 4]),
        ipv6([0x20, 0x01, 0x0d, 0xb8, 0x01, 0x22, 0x03, 8, 0, 8, 4, 4]),
        ipv6([0x20, 0x01, 0x0d, 0xb8, 0x01, 0x22, 0x03, 0x44, 0, 8, 8, 4, 4]),
        ipv6([0x20, 0x01, 0x0d, 0xb8, 0x01, 0x22, 0x03, 0x44], google),
    ]
    for (translated, other) in zip(examples, others) {
        expect(Nat64(from: translated, for: address)?.translate(google), other)
    }
    expect(Nat64(from: examples[0], for: google), nil, "다른 주소를 적은 것")
    expect(Nat64(from: ipv6([0x26, 0x06, 0x47], [0x11, 0x11]), for: [1, 1, 1, 1]), nil, "변환한 것이 아닌 주소")
}

func testWelcome() {
    let link = [Subnet(address: [172, 20, 10, 1], mask: [255, 255, 255, 240])]
    let (tablet, stranger, cable): ([UInt8], [UInt8], [UInt8]) = ([172, 20, 10, 2], [172, 20, 10, 17], [127, 0, 0, 1])
    func welcomed(_ entrance: Entrance, in subnets: [Subnet]) -> [Bool] {
        [tablet, stranger, cable, [127, 9, 9, 9], [128, 0, 0, 1], nil].map { entrance.welcomes($0, in: subnets) }
    }
    // 케이블로 온 접속은 언제나 받는다. 나머지는 이어진 대역 안에 있어야 한다.
    for entrance in [Entrance.wifiAndCable, .tethering] {
        expect(welcomed(entrance, in: link), [true, false, true, true, false, false])
        expect(welcomed(entrance, in: []), [false, false, true, true, false, false])
    }
    expect(welcomed(.anywhere, in: []), [true, true, true, true, true, true])

    // 탭의 주소가 아니라, 탭이 들어온 이 iPhone의 주소를 기억해야 한다.
    let wifi = Subnet(address: [192, 168, 49, 50], mask: [255, 255, 255, 0])
    expect([tablet, stranger, cable, [192, 168, 49, 1]].map((link + [wifi]).ownAddress), [[172, 20, 10, 1], nil, nil, [192, 168, 49, 50]])
    // 공유기의 넓은 대역이 핫스팟의 좁은 대역을 품을 수 있다.
    let router = Subnet(address: [172, 20, 5, 5], mask: [255, 255, 0, 0])
    for both in [[router] + link, link + [router]] {
        expect([tablet, stranger].map(both.ownAddress), [[172, 20, 10, 1], [172, 20, 5, 5]])
    }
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
    expect(LaunchOptions(["--wifi"]).wifi, true)
    expect(all.wifi, false)
    let check = LaunchOptions(["--check", "--cellular", "en0", "--offered"])
    expect(check.check, true)
    expect(check.cellularAlias, "en0")
    expect([check.offered, all.offered], [true, false])
    expect(LaunchOptions(["-link", "bridge100"]).linkAlias, "bridge100")
    let look = LaunchOptions(["-show", "code", "-settings", "-landscape"])
    expect(look.sample, "code")
    expect([look.settings, look.landscape, all.settings, all.landscape], [true, true, false, false])
    expect(LaunchOptions(["-show"]).rejected, ["-show"])
    expect(LaunchOptions(["-cellular"]).rejected, ["-cellular"])
    expect(LaunchOptions(["-link"]).rejected, ["-link"])
    let bad = LaunchOptions(["-NSDoubleLocalizedStrings", "YES", "-port", "70000", "-code", "12", "-egress", "wifi", "-port"])
    expect(bad.rejected, ["-NSDoubleLocalizedStrings", "YES", "-port", "-code", "-egress", "-port"])
    expect(bad.anyEgress, false)
}

func testGlance() {
    var status = ServerStatus()
    var around = Surroundings()
    func see(_ title: String, _ detail: String?, _ cord: Cord, _ actions: [Glance.Action], code: Bool = false, line: Int = #line) {
        expect(status.glance(in: around), Glance(cord: cord, title: title, detail: detail, showsCode: code, actions: actions), "\(line)")
    }
    see("꺼짐", nil, .loose, [.turnOn])
    status.listener = .opening
    see("켜는 중", nil, .ready, [.turnOff])
    status.listener = .failed(.EADDRINUSE)
    see("다른 앱과 포트 겹침", "a-Shell이나 프록시 앱 종료", .stuck, [.turnOff])
    for code in [POSIXErrorCode.EPERM, nil] {
        status.listener = .failed(code)
        see("태블릿을 받을 수 없음", "껐다 켜기", .stuck, [.turnOff])
    }
    // 새로 받지는 못해도 와 있던 태블릿은 그대로 있을 수 있다.
    status.tablet = .connected
    see("태블릿을 받을 수 없음", "껐다 켜기", .stuckWithTablet, [.turnOff])
    status.listener = .failed(.EADDRINUSE)
    see("다른 앱과 포트 겹침", "a-Shell이나 프록시 앱 종료", .stuckWithTablet, [.turnOff])
    status.tablet = .absent

    // 케이블로는 언제나 받으므로 Wi-Fi가 없는 것은 문제가 아니다. 붙어 있어도 태블릿의 것인지 모른다. 늘 이어질 두 길을 말한다.
    status.cellular = .available
    status.listener = .open
    see("태블릿 기다리는 중", "태블릿 Wi-Fi나 케이블로 연결", .ready, [.turnOff])
    expect(status.linkText, "없음")
    status.linkAddress = "169.254.7.7"
    status.isSelfAssigned = true
    see("태블릿 기다리는 중", "Wi-Fi 주소 없음, Wi-Fi 껐다 켜기", .ready, [.turnOff])
    status.linkAddress = "192.168.0.5"
    status.isSelfAssigned = false
    see("태블릿 기다리는 중", "태블릿 Wi-Fi나 케이블로 연결", .ready, [.turnOff])
    expect(status.linkText, "192.168.0.5")

    // 막 켠 동안에는 더 기다려 본다. 이 앱의 셀룰러를 꺼 둔 것은 기다려도 그대로다.
    around.isSettling = true
    for cellular in [ServerStatus.Cellular.unavailable, .silent] {
        status.cellular = cellular
        see("켜는 중", nil, .ready, [.turnOff])
    }
    status.cellular = .denied
    see("이 앱의 셀룰러 꺼짐", nil, .stuck, [.turnOff, .openSettings])
    around.isSettling = false
    status.cellular = .unavailable
    see("셀룰러 없음", "셀룰러 데이터, 에어플레인 모드 확인", .stuck, [.turnOff, .check])
    status.hasVpn = true
    see("셀룰러 없음", "셀룰러 데이터, 에어플레인 모드, VPN 확인", .stuck, [.turnOff, .check])
    status.cellular = .silent
    see("셀룰러 응답 없음", "신호 확인", .stuck, [.turnOff, .check])
    status.cellular = .denied
    see("이 앱의 셀룰러 꺼짐", nil, .stuck, [.turnOff, .openSettings])
    // 태블릿이 와 있으면 나머지 두 가닥은 태블릿까지 간다.
    status.tablet = .connected
    see("이 앱의 셀룰러 꺼짐", nil, .stuckWithTablet, [.turnOff, .openSettings])
    status.cellular = .unavailable
    see("셀룰러 없음", "셀룰러 데이터, 에어플레인 모드, VPN 확인", .stuckWithTablet, [.turnOff, .check])
    // 셀룰러에 문제가 있어도 태블릿이 묻는 코드를 가리지 않는다.
    for cellular in [ServerStatus.Cellular.unavailable, .silent, .denied] {
        status.cellular = cellular
        for tablet in [ServerStatus.Tablet.withoutCode, .wrongCode] {
            status.tablet = tablet
            see("", "태블릿에 입력", .code, [.turnOff], code: true)
        }
        status.tablet = .tooManyWrongCodes
        see("여러 번 틀림", nil, .stuckWithTablet, [.turnOff, .makeNewCode])
    }

    status.cellular = .available
    status.tablet = .tooManyWrongCodes
    see("여러 번 틀림", nil, .stuckWithTablet, [.turnOff, .makeNewCode])
    // 코드를 새로 만들면 태블릿은 옛 코드로 다시 와 본다. 사용자가 틀린 것이 아니므로 틀렸다고 하지 않는다.
    status.tablet = .wrongCode
    see("", "태블릿에 입력", .code, [.turnOff], code: true)

    status.tablet = .connected
    status.cellular = .detour
    see("연결됨", "다른 앱을 써도 됨, 이 앱을 종료하면 끊김", .whole, [.turnOff])
    around.worksInBackground = false
    see("연결됨", "지금은 이 화면 켜 두기", .whole, [.turnOff])
    status.cellular = .silent
    see("셀룰러 응답 없음", "신호 확인\n지금은 이 화면 켜 두기", .stuckWithTablet, [.turnOff, .check])
    around.worksInBackground = true

    // 셀룰러가 막 사라졌으면 아직 말하지 않는다. 응답 없음은 벌써 기다려 본 것이고, 꺼짐은 사용자가 한 일이다.
    around.hasJustLostCellular = true
    see("셀룰러 응답 없음", "신호 확인", .stuckWithTablet, [.turnOff, .check])
    status.cellular = .denied
    see("이 앱의 셀룰러 꺼짐", nil, .stuckWithTablet, [.turnOff, .openSettings])
    status.cellular = .unavailable
    see("연결됨", "다른 앱을 써도 됨, 이 앱을 종료하면 끊김", .whole, [.turnOff])
    status.tablet = .absent
    see("태블릿 기다리는 중", "태블릿 Wi-Fi나 케이블로 연결", .ready, [.turnOff])
    // 켜자마자 잡혔다가 사라져도 ‘켜는 중’으로 돌아가지 않는다.
    around.isSettling = true
    around.loseCellular()
    see("태블릿 기다리는 중", "태블릿 Wi-Fi나 케이블로 연결", .ready, [.turnOff])
    around.hasJustLostCellular = false
    see("셀룰러 없음", "셀룰러 데이터, 에어플레인 모드, VPN 확인", .stuck, [.turnOff, .check])
    let all: [ServerStatus.Cellular] = [.available, .detour, .silent, .unavailable, .denied]
    for old in all {
        for new in all {
            var before = ServerStatus(), after = ServerStatus()
            (before.cellular, after.cellular) = (old, new)
            expect(after.hasLostCellular(since: before), [.available, .detour].contains(old) && new == .unavailable, "\(old) → \(new)")
        }
    }

    // 어떤 상황이 겹쳐도 줄이 글과 다른 말을 하지 않는다.
    for listener in [ServerStatus.Listener.stopped, .opening, .open, .failed(.EADDRINUSE), .failed(nil)] {
        for cellular in all {
            for tablet in [ServerStatus.Tablet.absent, .withoutCode, .wrongCode, .tooManyWrongCodes, .connected] {
                for (isSettling, hasJustLost) in [(false, false), (true, false), (false, true), (true, true)] {
                    var status = ServerStatus()
                    (status.listener, status.cellular, status.tablet) = (listener, cellular, tablet)
                    let glance = status.glance(in: Surroundings(isSettling: isSettling, hasJustLostCellular: hasJustLost))
                    let what = "\(listener) \(cellular) \(tablet) \(isSettling) \(hasJustLost): \(glance)"
                    let isCalm = ["꺼짐", "켜는 중", "태블릿 기다리는 중", "연결됨"].contains(glance.title)
                    expect([.stuck, .stuckWithTablet, .code].contains(glance.cord), !isCalm, what)
                    expect(glance.cord == .loose, glance.title == "꺼짐", what)
                    expect(glance.cord == .whole, glance.title == "연결됨", what)
                    expect(glance.cord == .code, glance.showsCode, what)
                    if glance.cord == .stuck { expect(tablet, .absent, what) }
                    if [.stuckWithTablet, .code, .whole].contains(glance.cord) { expect(tablet != .absent, true, what) }
                    expect(glance.actions.first, listener == .stopped ? .turnOn : .turnOff, what)
                }
            }
        }
    }
    status.upPerSecond = 1200
    status.downPerSecond = 3_400_000
    expect(status.downText, "3.4MB/초")
    expect(status.upText, "1.2KB/초")

    // ci/iphone/simulator.sh가 이 이름으로 화면을 찍는다.
    let samples = ["off": "꺼짐", "busy": "다른 앱과 포트 겹침", "lost": "셀룰러 없음", "waiting": "태블릿 기다리는 중", "noaddress": "태블릿 기다리는 중", "code": "",
                   "blocked": "여러 번 틀림", "denied": "이 앱의 셀룰러 꺼짐", "vpn": "셀룰러 없음", "silent": "셀룰러 응답 없음",
                   "connected": "연결됨", "call": "연결됨"]
    for (name, title) in samples {
        expect(Sample(name).map { $0.status.glance(in: $0.surroundings).title }, title, name)
    }
    expect(Sample("없는 이름") == nil, true)
}

/// 점에서 선까지의 거리. 선의 끝이 가장 가까우면 isPast다. 선의 끝은 반듯하게 잘려서 그 너머로는 그려지지 않는다.
func distance(_ point: CGPoint, _ line: [CGPoint]) -> (length: CGFloat, isPast: Bool) {
    var nearest = (length: CGFloat.infinity, isPast: true)
    for step in 1..<line.count where abs(line[step].x - point.x) < 20 {
        let from = line[step - 1], dx = line[step].x - from.x, dy = line[step].y - from.y, square = dx * dx + dy * dy
        guard square > 0 else { continue }
        let share = ((point.x - from.x) * dx + (point.y - from.y) * dy) / square, along = min(1, max(0, share))
        let length = hypot(point.x - from.x - along * dx, point.y - from.y - along * dy)
        if length < nearest.length { nearest = (length, share < 0 && step == 1 || share > 1 && step == line.count - 1) }
    }
    return nearest
}

func testCord() {
    let middle = CordShape.height / 2, half = CordShape.thickness / 2
    func curves(_ cord: Cord, _ shape: CordShape) -> [CordCurve] { shape.curves(shape.pose(cord, near: CordShape.phase)) }
    func reach(_ curves: [CordCurve]) -> CGFloat { curves.flatMap { $0.points.map { abs($0.y - middle) } }.max()! + half }
    /// 한 가닥이 빠져 곧게 내려와 있다.
    func hangs(_ curves: [CordCurve]) -> Bool { curves[2].points.suffix(4).allSatisfy { $0.x == curves[2].points.last!.x } }
    /// 화면 밖의 태블릿까지 가는 가닥의 수.
    let leaving: [Cord: Int] = [.loose: 0, .ready: 0, .stuck: 0, .stuckWithTablet: 2, .code: 2, .whole: 3]
    for (width, beyond) in [(320, 0), (375, 0), (393, 0), (440, 0), (793, 59)] as [(CGFloat, CGFloat)] {
        let shape = CordShape(width: width, middle: middle, beyond: beyond)
        for cord in Cord.allCases {
            let curves = curves(cord, shape), what = "\(width) \(cord)", leaving = leaving[cord]!
            expect(curves.count, 3)
            expect(reach(curves) <= middle, true, "\(what): 틀 안에 있다, \(reach(curves))")
            for (strand, curve) in curves.enumerated() {
                let first = curve.points[0], last = curve.points.last!
                expect(first.x == CordShape.start && abs(first.y - middle) <= middle - shape.band.from.y, true, "세 가닥은 묶은 띠 안에서 시작한다")
                let isOutside = last.x > width + CordShape.thickness, isInside = last.x + half < width - beyond - 15
                expect(strand < leaving ? isOutside : isInside, true, "\(what) \(last)")
                expect(CordPiece.inOrder([curve]).flatMap(\.ends).sorted { $0.x < $1.x } == [first, last], true, "\(what): 두 끝은 둥글다")
            }
            let ends = curves.dropFirst(leaving).map { $0.points.last!.y }
            expect(zip(ends, ends.dropFirst()).allSatisfy { $0 + 10 < $1 }, true, "\(what): 풀린 끝은 떨어져 있다, \(ends)")
            expect(hangs(curves), [.stuck, .stuckWithTablet, .code].contains(cord), what)
            checkPicture(curves, width, what)
            expect(crumbs(curves), [], "\(what): 묶은 띠 옆의 부스러기")
        }

        // 꺼지면 거의 풀려 있고, 이 iPhone에서 막힌 자리는 기다리는 자리 그대로이고, 코드는 태블릿 쪽이고, 다 이어지면 화면 밖이다.
        func front(_ cord: Cord) -> CGFloat { shape.pose(cord, near: CordShape.phase).front }
        let splits = Cord.allCases.map { (front($0) * (width - beyond - 67)).rounded() }
        expect(Array(splits.prefix(4)), [30, 114, 114, 114], "\(width): 갈라지는 자리")
        expect(front(.code) > 0.7 && front(.code) < 0.9 && front(.whole) >= shape.edge, true, "\(width): \(splits)")

        func place(_ curve: CordCurve, _ x: CGFloat) -> (y: CGFloat, isOver: Bool)? {
            guard let step = curve.points.firstIndex(where: { $0.x > x }), step > 0 else { return nil }
            let (from, to) = (curve.points[step - 1], curve.points[step])
            return (CordShape.mix(from.y, to.y, (x - from.x) / (to.x - from.x)), curve.isOver(step - 1))
        }

        // 묶인 끝의 모습은 늘 같다. 무늬가 위아래로 뒤집힌 것도 같은 모습이다.
        func tiedEnd(_ cord: Cord, near phase: CGFloat = CordShape.phase, _ way: CGFloat = 1) -> [CGFloat] {
            let curves = shape.curves(shape.pose(cord, near: phase))
            return stride(from: CordShape.start, to: CordShape.start + 30, by: 3).flatMap { x in
                curves.map { way * (place($0, x)!.y - middle) }.sorted()
            }
        }
        for cord in Cord.allCases {
            for phase in stride(from: CGFloat(-0.5), to: 0.5, by: 0.11) {
                let isSame = [1, -1].contains { zip(tiedEnd(.ready), tiedEnd(cord, near: phase, $0)).allSatisfy { abs($0 - $1) < 0.2 } }
                expect(isSame, true, "\(width) \(cord) \(phase): 묶인 끝")
            }
        }

        // 어느 가닥이나 다른 가닥을 만날 때마다 위로, 아래로 번갈아 지나간다. 셋이 둘로 줄어드는 자리에서도 그렇다.
        for cord in [Cord.stuckWithTablet, .code, .whole] {
            let curves = curves(cord, shape)
            var turns: [[Bool]] = [[], [], []]
            for x in stride(from: CordShape.start, to: width, by: 1) {
                for (one, other) in [(0, 1), (1, 2), (0, 2)] {
                    guard let a = place(curves[one], x), let b = place(curves[other], x), let c = place(curves[one], x + 1),
                          let d = place(curves[other], x + 1), (a.y < b.y) != (c.y < d.y) else { continue }
                    turns[one].append(a.isOver)
                    turns[other].append(b.isOver)
                }
            }
            for turns in turns {
                expect(turns.count > 3 && zip(turns, turns.dropFirst()).allSatisfy { $0 != $1 }, true, "\(width) \(cord) \(turns)")
            }
        }

        // 이 iPhone에서 막히면 땋인 자리는 기다릴 때 그대로이고 한 가닥만 빠져 할 일 버튼 위로 내려온다.
        // 끄기는 102에서 끝나고, 할 일 버튼은 110에서 시작해 가장 짧은 것도 210까지는 간다.
        let ready = curves(.ready, shape), stuck = curves(.stuck, shape)
        expect(ready.prefix(2).map(\.points) == stuck.prefix(2).map(\.points), true)
        for cord in [Cord.stuck, .stuckWithTablet, .code] {
            let end = curves(cord, shape)[2].points.last!
            expect(end.y > middle + 30, true, "\(width) \(cord) \(end)")
            if cord == .code {
                expect(end.x > (width - beyond) / 2 + CordShape.thickness, true, "\(width): 코드를 넣을 태블릿 쪽에서 빠진다")
            } else {
                expect(end.x - half > 110 && end.x + half < 210, true, "\(width) \(cord) \(end)")
            }
        }
    }

    // 어느 모습에서 어느 모습으로 가도 틀을 벗어나지 않고, 가던 길에 마음을 바꿔도 보이는 곳이 튀지 않는다.
    let shape = CordShape(width: 393, middle: middle), start = Date()
    func isSame(_ one: [CordCurve], _ other: [CordCurve], upTo width: CGFloat = 393) -> Bool {
        zip(one, other).allSatisfy { one, other in
            one.points == other.points || [(one, other), (other, one)].allSatisfy { one, other in
                one.points.allSatisfy { $0.x > width || distance($0, other.points).length < 0.1 }
            }
        }
    }
    for from in Cord.allCases {
        for to in Cord.allCases where to != from {
            let motion = CordMotion(from), rest = curves(from, shape), aim = curves(to, shape)
            motion.move(to: to, in: shape, at: start)
            expect(isSame(rest, motion.curves(in: shape, at: start)), true, "\(from) → \(to)")
            let (last, done) = (motion.curves(in: shape, at: start + 0.5599), motion.curves(in: shape, at: .distantFuture))
            expect(isSame(last, done), true, "\(from) → \(to)")
            for time in stride(from: 0, to: CordMotion.duration, by: 0.02) {
                let curves = motion.curves(in: shape, at: start + time)
                expect(reach(curves) <= middle, true, "\(from) → \(to) \(time) \(reach(curves))")
                // 태블릿까지 가 있던 가닥은 움직이는 동안에도 가 있다.
                let gone = curves.filter { $0.points.last!.x > shape.width }.count, ends = [leaving[from]!, leaving[to]!].sorted()
                expect((ends[0]...ends[1]).contains(gone), true, "\(from) → \(to) \(time): 나가 있는 가닥 \(gone)")
                // 화면 끝으로 나가거나 거기서 들어오는 동안에도 빠진 가닥은 빠진 채다.
                if from == .whole || to == .whole { expect(hangs(curves), hangs(rest) || hangs(aim), "\(from) → \(to) \(time)") }
                // 태블릿이 오거나 떠나는 동안에는 두 가닥이 꼬이거나 풀리기만 한다.
                if Set([from, to]) == [.stuck, .stuckWithTablet] { checkPicture(curves, shape.width, "\(from) → \(to) \(time)") }
            }
            // 땋인 물결은 되도록 조금만 밀린다. 이어지는 동안에는 무늬 반 칸까지다.
            expect(abs(shape.pose(to, near: 0.5).phase - 0.5) <= (to == .whole ? 1 / 12 : 0.5), true, "\(to): 물결이 많이 밀린다")
            for (time, next) in zip([0.04, 0.12, 0.2, 0.28, 0.36, 0.48], Cord.allCases) where next != to {
                let motion = CordMotion(from), now = start + time
                motion.move(to: to, in: shape, at: start)
                let before = motion.curves(in: shape, at: now)
                motion.move(to: next, in: shape, at: now)
                expect(isSame(before, motion.curves(in: shape, at: now)), true, "\(from) → \(to) \(time) → \(next)")
            }
        }
    }

    // 가로 화면에서는 줄이 다 이어질 때 풀린 데가 하나도 남지 않는 순간이 있다. 그때도 모든 점이 틀 안에 있다.
    for (width, beyond) in [(736, 0), (793, 59)] as [(CGFloat, CGFloat)] {
        let shape = CordShape(width: width, middle: middle, beyond: beyond)
        for from in Cord.allCases {
            for to in Cord.allCases where to != from {
                let motion = CordMotion(from)
                motion.move(to: to, in: shape, at: start)
                let (first, last) = (motion.curves(in: shape, at: start), motion.curves(in: shape, at: start + 0.5599))
                expect(isSame(curves(from, shape), first, upTo: width), true, "\(width) \(from) → \(to): 처음")
                expect(isSame(last, motion.curves(in: shape, at: .distantFuture), upTo: width), true, "\(width) \(from) → \(to): 끝")
                for time in stride(from: 0, to: CordMotion.duration, by: to == .whole ? 0.01 : 0.05) {
                    let points = motion.curves(in: shape, at: start + time).flatMap(\.points)
                    let isInside = points.allSatisfy { $0.x.isFinite && abs($0.y - middle) + half <= middle }
                    expect(isInside, true, "\(width) \(from) → \(to) \(time)")
                }
            }
        }
    }

    func covers(_ line: [CGPoint], _ width: CGFloat, _ point: CGPoint) -> Bool {
        let away = distance(point, line)
        return !away.isPast && away.length < width / 2
    }

    /// CordView가 그리는 차례대로 그리고 나면 그 점에 먹이 남는지.
    func isInked(_ point: CGPoint, by pieces: [CordPiece]) -> Bool {
        pieces.reduce(false) { isInked, piece in
            covers(piece.joined, CordShape.thickness, point)
                || isInked && !(piece.height > 0 && covers(piece.line, CordShape.thickness + CordShape.gap, point))
        }
    }

    /// 묶은 띠 바로 옆에서 가닥들이 겹치고 남은 작은 조각들의 넓이. 반 포인트짜리 칸으로 본다.
    func crumbs(_ curves: [CordCurve]) -> [Int] {
        let left = CordShape.start + half + CordShape.gap, columns = 30, rows = 72
        let pieces = CordPiece.inOrder(curves).filter { $0.line[0].x < left + CGFloat(columns) / 2 + 5 }
        var inked = Set((0..<columns * rows).filter { cell in
            isInked(CGPoint(x: left + CGFloat(cell % columns) / 2, y: middle + CGFloat(cell / columns - rows / 2) / 2), by: pieces)
        })
        var sizes: [Int] = []
        while let first = inked.popFirst() {
            var left = [first], cells: [Int] = []
            while let cell = left.popLast() {
                cells.append(cell)
                let column = cell % columns
                for next in [cell - columns, cell + columns, column > 0 ? cell - 1 : -1, column + 1 < columns ? cell + 1 : -1]
                where inked.remove(next) != nil { left.append(next) }
            }
            // 오른쪽으로 더 이어지는 것은 가닥이다.
            if cells.count < 48 && !cells.contains(where: { $0 % columns == columns - 1 }) { sizes.append(cells.count) }
        }
        return sizes
    }

    /// 위로 지나가는 가닥은 끊기지 않고, 그 밑으로 지나가는 가닥과는 어디서나 틈이 있다.
    func checkPicture(_ curves: [CordCurve], _ width: CGFloat, _ what: String) {
        let pieces = CordPiece.inOrder(curves)
        var gaps = 0, broken = 0, filled = 0
        for (strand, curve) in curves.enumerated() {
            let others = curves.indices.filter { $0 != strand }.map { curves[$0] }
            let over = others.flatMap { CordPiece.inOrder([$0]) }.filter { $0.height > 0 }.map(\.line)
            func isNear(_ point: CGPoint, _ width: CGFloat) -> Bool { over.contains { covers($0, width, point) } }
            for step in 1..<curve.points.count where curve.points[step].x < width {
                let (from, to) = (curve.points[step - 1], curve.points[step])
                for share in [0, 0.25, 0.5, 0.75] as [CGFloat] {
                    let point = CGPoint(x: CordShape.mix(from.x, to.x, share), y: CordShape.mix(from.y, to.y, share))
                    if curve.isOver(step - 1) {
                        // 위아래가 바뀌는 칸은 보지 않는다.
                        broken += isInked(point, by: pieces) || !curve.isOver(step) ? 0 : 1
                    } else if isNear(point, CordShape.thickness + CordShape.gap - 0.6) && !isNear(point, CordShape.thickness + 0.6) {
                        gaps += 1
                        filled += isInked(point, by: pieces) ? 1 : 0
                    }
                }
            }
        }
        expect([broken, filled], [0, 0], "\(what): 끊긴 곳과 메워진 틈")
        // 맞닿은 두 가닥이 둘 다 아래로 지나가면 틈이 없어 한 덩어리가 된다. 위아래가 바뀌는 자리에서만 잠깐 그렇다.
        var longest: CGFloat = 0
        for (one, other) in [(0, 1), (1, 2), (0, 2)] {
            let under = CordPiece.inOrder([curves[other]]).filter { $0.height < 0 }.map(\.line)
            var length: CGFloat = 0
            for step in 1..<curves[one].points.count where curves[one].points[step].x < width {
                let (from, to) = (curves[one].points[step - 1], curves[one].points[step])
                let isMerged = !curves[one].isOver(step) && under.contains { covers($0, CordShape.thickness * 2, to) }
                length = isMerged ? length + hypot(to.x - from.x, to.y - from.y) : 0
                longest = max(longest, length)
            }
        }
        expect(longest < 8, true, "\(what): 맞붙은 길이 \(longest)")
        expect(gaps > 10, true, "\(what): 틈 \(gaps)곳")
    }
}

func testTabletWatch() {
    let home: [UInt8] = [192, 168, 0, 5], tab: [UInt8] = [192, 168, 49, 50], hotspot: [UInt8] = [172, 20, 10, 1]
    /// 탭의 처지와 이 iPhone의 주소들, 그 가운데 탭이 들어와 있는 것들. closed번째에 핫스팟으로 받기를 껐다.
    func lost(_ steps: [(tablet: ServerStatus.Tablet, addresses: Set<[UInt8]>, arrivals: Set<[UInt8]>)], closed: Int = .max) -> [Bool] {
        var watch = TabletWatch()
        return steps.enumerated().map { number, step in
            var status = ServerStatus()
            status.entrance = number < closed ? .tethering : .wifiAndCable
            (status.tablet, status.addresses, status.arrivals) = step
            watch.see(status)
            return watch.isLost
        }
    }
    // Wi-Fi가 끊기거나 다른 Wi-Fi로 옮겨 가면 끊긴 것이고, 돌아오면 아니다.
    expect(lost([(.absent, [tab], []), (.connected, [tab], [tab]), (.absent, [], []), (.absent, [home], []),
                 (.absent, [tab], [])]), [false, false, true, true, false])
    // 연결된 적이 없는 탭은 끊길 수도 없다.
    expect(lost([(.absent, [tab], []), (.withoutCode, [tab], []), (.absent, [], [])]), [false, false, false])
    // 스스로 떠난 탭도 끊긴 것이 아니다.
    expect(lost([(.connected, [tab], [tab]), (.absent, [tab], [])]), [false, false])
    // 케이블로 온 탭은 주소가 생기거나 바뀌거나 사라져도 그대로다.
    expect(lost([(.connected, [], []), (.connected, [home], []), (.connected, [tab], []), (.connected, [], []),
                 (.absent, [], [])]), [false, false, false, false, false])
    // 케이블로도 이어져 있으면 Wi-Fi가 끊겨도 알릴 일이 아니다. 다시 Wi-Fi로 이어졌다가 끊기면 알린다.
    expect(lost([(.connected, [tab], [tab]), (.connected, [], []), (.connected, [tab], [tab]), (.absent, [], [])]),
           [false, false, false, true])
    // 주소가 여럿이면 탭이 들어온 것만 따진다.
    expect(lost([(.connected, [home, hotspot], [hotspot]), (.absent, [home], []), (.absent, [home, hotspot], [])]),
           [false, true, false])
    expect(lost([(.connected, [home, hotspot], [hotspot]), (.connected, [hotspot], [hotspot]), (.absent, [], [])]),
           [false, false, true])
    expect(lost([(.connected, [tab, hotspot], [tab, hotspot]), (.absent, [tab], []), (.absent, [], [])]),
           [false, false, true])
    // 핫스팟으로 받기를 끄면 핫스팟의 주소도 빠지지만, 사용자가 한 일이다. 그때 Wi-Fi로도 이어져 있던 탭은 그 뒤로도 지켜본다.
    expect(lost([(.connected, [home, hotspot], [hotspot]), (.absent, [home], []), (.absent, [], [])], closed: 1),
           [false, false, false])
    expect(lost([(.connected, [tab, hotspot], [tab, hotspot]), (.connected, [tab], [tab]), (.absent, [], [])], closed: 1),
           [false, false, true])
    // 스위치를 바꾸는 순간에 탭이 마침 연결되어 있지 않았어도, 남아 있는 주소로 들어왔던 탭은 그대로 지켜본다.
    expect(lost([(.connected, [tab, hotspot], [tab]), (.withoutCode, [tab], []), (.absent, [], [])], closed: 1),
           [false, false, true])
    expect(lost([(.connected, [home, tab], [tab]), (.absent, [home, tab], []), (.absent, [home], [])], closed: 1),
           [false, false, true])
}

func testLinkWatch() {
    let tab: [UInt8] = [192, 168, 49, 50], home: [UInt8] = [192, 168, 0, 5], own: [UInt8] = [169, 254, 7, 7]
    let start = ContinuousClock.now
    /// 이렇게 주소를 보았을 때 address로 온 연결의 처지.
    func fates(at address: [UInt8]?, _ seen: [(second: Int, addresses: [[UInt8]])]) -> [String] {
        var watch = LinkWatch()
        return seen.map { second, addresses in
            watch.see(addresses, at: start + .seconds(second))
            return watch.isHere(address) ? "있음" : watch.keeps(address) ? "지킴" : "끊음"
        }
    }
    // 60초 안에 같은 주소로 돌아오면 끊지 않는다. 그사이 다른 Wi-Fi에 다녀왔어도 같다.
    expect(fates(at: tab, [(0, [tab]), (9, [tab]), (10, []), (40, []), (41, [tab]), (42, []), (101, []), (102, [tab])]),
           ["있음", "있음", "지킴", "지킴", "있음", "지킴", "지킴", "있음"])
    expect(fates(at: tab, [(0, [tab]), (1, [own]), (3, [home]), (30, [tab])]), ["있음", "지킴", "지킴", "있음"])
    // 마지막으로 본 지 60초가 지나면 그만 기다린다. 앱이 멈춰 있어서 오래 보지 못했을 때도 같다.
    expect(fates(at: tab, [(0, [tab]), (60, [home]), (61, [home]), (62, [home])]), ["있음", "지킴", "끊음", "끊음"])
    expect(fates(at: tab, [(0, [tab]), (500, [])]), ["있음", "끊음"])
    expect(fates(at: tab, [(0, [tab]), (500, [tab])]), ["있음", "있음"])
    // 다른 주소가 생기거나 사라지는 것은 상관이 없고, 다른 주소가 남아 있어도 제 주소가 없으면 끝난다.
    expect(fates(at: tab, [(0, [home, tab]), (1, [tab]), (90, [tab]), (91, [home, tab])]), ["있음", "있음", "있음", "있음"])
    expect(fates(at: tab, [(0, [home, tab]), (1, [home]), (61, [home])]), ["있음", "지킴", "끊음"])
    // 케이블에는 주소가 없다.
    expect(fates(at: nil, [(0, []), (1, [tab]), (500, [])]), ["있음", "있음", "있음"])
    expect(LinkWatch().keeps(nil), true)

    /// 10초부터 14초까지 tab만 없다가 돌아왔고, 탭이 lastHeard에, 어느 쪽으로든 무엇이 lastActivity에 마지막으로 지나갔을 때.
    func shows(at address: [UInt8]?, _ seconds: [Int], lastHeard: Int = 0, lastActivity: Int) -> [Bool] {
        var watch = LinkWatch()
        for (second, addresses) in [(0, [tab, home]), (9, [tab, home]), (10, [home]), (13, [home]), (14, [tab, home]), (15, [tab, home])] {
            watch.see(addresses, at: start + .seconds(second))
        }
        return seconds.map {
            watch.hasTablet(at: address, lastHeard: start + .seconds(lastHeard), lastActivity: start + .seconds(lastActivity),
                            now: start + .seconds($0))
        }
    }
    // 돌아오면 바로 있다고 하고, 그 뒤로 20초 동안 조용하면 없다고 한다. 연결이 오래 남아 있다고 다시 믿지는 않는다.
    for lastActivity in [0, 13] {
        expect(shows(at: tab, [15, 33, 34, 500], lastActivity: lastActivity), [true, true, false, false])
    }
    // 인터넷이 보낸 것이 지나가면 다시 20초 동안 있다고 한다.
    expect(shows(at: tab, [50, 69, 70, 500], lastActivity: 50), [true, true, false, false])
    // 돌아온 뒤에 탭이 보냈거나 새로 들어왔으면 그 뒤로 조용해도 있는 것이다. 사라진 적이 없는 주소와 케이블도 같다.
    expect(shows(at: tab, [15, 500], lastHeard: 14, lastActivity: 14), [true, true])
    for address in [home, nil] { expect(shows(at: address, [15, 500], lastActivity: 0), [true, true]) }
    // 없는 동안에는 방금 지나간 것이 있고 다른 주소가 있어도 없다고 하고, 또 사라졌다가 돌아오면 다시 확인한다.
    var watch = LinkWatch()
    for (second, addresses) in [(0, [tab]), (10, []), (14, [tab]), (30, [home])] { watch.see(addresses, at: start + .seconds(second)) }
    let heard = start + .seconds(29)
    expect(watch.hasTablet(at: tab, lastHeard: heard, lastActivity: heard, now: start + .seconds(30)), false)
    watch.see([tab], at: start + .seconds(31))
    expect(watch.hasTablet(at: tab, lastHeard: heard, lastActivity: heard, now: start + .seconds(50)), true)
    expect(watch.hasTablet(at: tab, lastHeard: heard, lastActivity: heard, now: start + .seconds(51)), false)
}

#if canImport(Darwin)
/// 여기서 빠진 종류로 들어온 접속은 모두 거절된다.
func testEntranceKinds() {
    expect(Entrance.wifiAndCable.kinds, [.wifi])
    expect(Entrance.tethering.kinds, [.wifi, .wired, .other])
}
#endif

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
testNat64()
testWelcome()
testPairingCode()
testTraffic()
testLaunchOptions()
testGlance()
testCord()
testTabletWatch()
testLinkWatch()
#if canImport(Darwin)
testEntranceKinds()
#endif
testSilence()
print("\(checks) checks, \(failures) failures")
exit(failures == 0 ? 0 : 1)
