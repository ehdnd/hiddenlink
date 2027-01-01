import Foundation

// 앱과 같은 서버를 명령줄에서 돌리는 시험용 프로그램. 따로 정하지 않으면 어디서 온 연결이든 받는다.
// 표준 입력에 여섯 자리 숫자를 한 줄 쓰면 그것을 새 코드로 삼는다.

let options = LaunchOptions(Array(CommandLine.arguments.dropFirst()))
guard options.rejected.isEmpty else {
    let usage = """
        잘못된 인자: \(options.rejected.joined(separator: " "))
        사용법: hiddenlink-cli [--port 7890] [--code 123456] [--egress cellular|any] [--cellular en0 [--offered]] [--tethering | --wifi] [--link bridge100] [--check]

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
configuration.entrance = options.tethering ? .tethering : options.wifi ? .wifiAndCable : .anywhere
configuration.cellularOnly = !options.anyEgress
configuration.cellularAlias = options.cellularAlias
configuration.isAliasOffered = options.offered
configuration.linkAlias = options.linkAlias

setvbuf(stdout, nil, _IOLBF, 0)
print("code \(configuration.code)")

let server = SocksServer(configuration: configuration)
var tabletWatch = TabletWatch()
server.onStatus = { status in
    tabletWatch.see(status)
    if status.listener == .open {
        print("listening \(status.port)", terminator: " ")
    } else {
        print("not listening: \(status.listener)", terminator: " ")
    }
    print("address=\(status.linkAddress ?? "none") cellular=\(status.cellular) tablet=\(status.tablet) cable=\(status.isOnCable)",
          "connections=\(status.connections) lost=\(tabletWatch.isLost) up=\(status.up) down=\(status.down)")
}
server.start()
Thread.detachNewThread {
    while let line = readLine() {
        if PairingCode.isValid(line) { server.changeCode(to: line) }
    }
}

// 앱의 스위치처럼, 켜 둔 채로 개인용 핫스팟으로 받기를 켜고 끈다.
signal(SIGUSR1, SIG_IGN)
let entranceSwitch = DispatchSource.makeSignalSource(signal: SIGUSR1)
entranceSwitch.setEventHandler {
    configuration.entrance = configuration.entrance == .tethering ? .wifiAndCable : .tethering
    server.changeEntrance(to: configuration.entrance)
}
entranceSwitch.activate()
dispatchMain()
