import Foundation

/// 시험할 때 쓰는 실행 인자: -autostart, -check, -egress cellular|any, -tethering, -cellular 인터페이스, -link 인터페이스, -port N, -code NNNNNN,
/// -tablet QR 코드의 글자, -photo 사진 파일, -window
struct LaunchOptions: Equatable {
    var autostart = false
    /// 셀룰러 검사를 바로 한다.
    var check = false
    var anyEgress = false
    /// 유선이나 개인용 핫스팟으로 들어온 연결도 받는다. 없으면 앱은 저장해 둔 설정을 따른다.
    var tethering = false
    /// 셀룰러로 여길 인터페이스.
    var cellularAlias: String?
    /// 이것만 탭과 이어진 것으로 여길 인터페이스.
    var linkAlias: String?
    var port: UInt16?
    var code: String?
    /// 묻지 않고 짝을 짓고 에어드롭 통로로 잇는다.
    var tablet: PairedTablet?
    /// 사용자가 짝을 지으려고 고른 것으로 여길 사진.
    var photo: String?
    /// 에어드롭 창을 열어 둔 채 시작한다.
    var window = false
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
            case "cellular":
                cellularAlias = rest.popFirst()
                isValid = cellularAlias != nil
            case "link":
                linkAlias = rest.popFirst()
                isValid = linkAlias != nil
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
            case "tablet":
                tablet = rest.popFirst().flatMap { PairedTablet($0) }
                isValid = tablet != nil
            case "photo":
                photo = rest.popFirst()
                isValid = photo != nil
            case "window":
                window = true
            default:
                isValid = false
            }
            if !isValid { rejected.append(argument) }
        }
    }
}
