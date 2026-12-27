import Foundation

struct ServerConfiguration: Equatable {
    var port: UInt16 = 7890
    var code: String
    /// 아래 두 제한은 시험할 때만 푼다.
    var wifiOnly = true
    var cellularOnly = true
}

/// 화면에 보여 줄 서버의 현재 모습.
struct ServerStatus: Equatable {
    enum Listener: Equatable {
        case stopped
        case noWifi
        /// Wi-Fi에는 들어갔지만 DHCP 주소를 받지 못해 스스로 정한 169.254.x.x만 있다.
        case noAddress
        case opening
        case open
        case failed(POSIXErrorCode?)
    }

    enum Cellular {
        case available
        case unavailable
        /// 설정에서 이 앱의 셀룰러 사용을 껐다.
        case denied
    }

    enum Tablet {
        case absent
        /// 서버를 찾았지만 코드를 아직 모른다.
        case withoutCode
        case wrongCode
        /// 틀린 코드가 여러 가지 들어와서 코드를 새로 만들기 전에는 받지 않는다.
        case tooManyWrongCodes
        case connected
    }

    var listener = Listener.stopped
    var port: UInt16 = 0
    var wifiAddress: String?
    var cellular = Cellular.unavailable
    var tablet = Tablet.absent
    var connections = 0
    var up = 0
    var down = 0
    var upPerSecond = 0
    var downPerSecond = 0
}
