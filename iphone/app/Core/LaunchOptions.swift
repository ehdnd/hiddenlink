import Foundation

/// 시험할 때 쓰는 실행 인자: -autostart, -check, -egress cellular|any, -tethering, -wifi, -cellular 인터페이스, -offered, -link 인터페이스, -port N, -code NNNNNN, -show 상태, -settings, -landscape
struct LaunchOptions: Equatable {
    var autostart = false
    /// 셀룰러 검사를 바로 한다.
    var check = false
    var anyEgress = false
    /// 유선이나 개인용 핫스팟으로 들어온 연결도 받는다. 없으면 앱은 저장해 둔 설정을 따른다.
    var tethering = false
    /// 명령줄 서버도 앱의 기본값처럼 Wi-Fi와 케이블로 온 것만 받는다. 앱에서는 아무 일도 하지 않는다.
    var wifi = false
    /// 셀룰러로 여길 인터페이스.
    var cellularAlias: String?
    /// 그 인터페이스를 시스템이 권한 것으로 여긴다. 실제 iPhone에서는 거의 늘 그렇다.
    var offered = false
    /// 이것만 탭과 이어진 것으로 여길 인터페이스.
    var linkAlias: String?
    /// 서버를 켜지 않고 이 상태의 화면만 보여 준다. 이름은 Sample에 있다.
    var sample: String?
    /// 설정 화면부터 연다.
    var settings = false
    /// 가로로 돌려 놓는다.
    var landscape = false
    var port: UInt16?
    var code: String?
    /// 모르는 인자와 값이 잘못된 인자.
    var rejected: [String] = []

    init(_ arguments: [String]) {
        var rest = arguments[...]
        while let argument = rest.popFirst() {
            var isValid = true
            switch argument.drop(while: { $0 == "-" }) {
            case "autostart":
                autostart = true
            case "check":
                check = true
            case "tethering":
                tethering = true
            case "wifi":
                wifi = true
            case "cellular":
                cellularAlias = rest.popFirst()
                isValid = cellularAlias != nil
            case "offered":
                offered = true
            case "link":
                linkAlias = rest.popFirst()
                isValid = linkAlias != nil
            case "show":
                sample = rest.popFirst()
                isValid = sample != nil
            case "settings":
                settings = true
            case "landscape":
                landscape = true
            case "egress":
                let value = rest.popFirst()
                anyEgress = value == "any"
                isValid = value == "any" || value == "cellular"
            case "port":
                port = rest.popFirst().flatMap { UInt16($0) }
                isValid = port != nil
            case "code":
                code = rest.popFirst().flatMap { PairingCode.isValid($0) ? $0 : nil }
                isValid = code != nil
            default:
                isValid = false
            }
            if !isValid { rejected.append(argument) }
        }
    }
}
