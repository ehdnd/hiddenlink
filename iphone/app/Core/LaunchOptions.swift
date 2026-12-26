import Foundation

/// 시험할 때 쓰는 실행 인자: -autostart, -egress cellular|any, -port N, -code NNNNNN
struct LaunchOptions: Equatable {
    var autostart = false
    var anyEgress = false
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
