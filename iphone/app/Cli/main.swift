import Foundation

// 앱과 같은 서버를 명령줄에서 돌리는 시험용 프로그램. 어디서 온 연결이든 받는다.

let options = LaunchOptions(Array(CommandLine.arguments.dropFirst()))
guard options.rejected.isEmpty else {
    let usage = """
        잘못된 인자: \(options.rejected.joined(separator: " "))
        사용법: hiddenlink-cli [--port 7890] [--code 123456] [--egress cellular|any] [--cellular en0] [--tethering] [--link bridge100] [--tablet hiddenlink://tab?k=…] [--check]

        """
    FileHandle.standardError.write(Data(usage.utf8))
    exit(2)
}

if options.check {
    CellularCheck.run(alias: options.cellularAlias) { report in
        print(report)
        exit(0)
    }
    dispatchMain()
}

var configuration = ServerConfiguration(code: options.code ?? PairingCode.generate())
configuration.port = options.port ?? configuration.port
configuration.entrance = options.tethering ? .wifiAndTethering : .anywhere
configuration.cellularOnly = !options.anyEgress
configuration.cellularAlias = options.cellularAlias
configuration.linkAlias = options.linkAlias
configuration.tablet = options.tablet

setvbuf(stdout, nil, _IOLBF, 0)
print("code \(configuration.code)")

let server = SocksServer(configuration: configuration)
server.onStatus = { status in
    if status.listener == .open {
        print("listening \(status.port)", terminator: " ")
    } else {
        print("not listening: \(status.listener)", terminator: " ")
    }
    print("address=\(status.linkAddress ?? "none") cellular=\(status.cellular) tablet=\(status.tablet) cable=\(status.way == .cable)",
          "airdrop=\(status.airDrop) connections=\(status.connections) up=\(status.up) down=\(status.down)")
}
server.onNote = { print("기록: \($0)") }
server.start()
dispatchMain()
