import Foundation

/// 탭이 들어올 수 있는 길.
enum Entrance {
    case wifi
    /// 블루투스나 USB로 테더링 또는 개인용 핫스팟을 나누는 사이인 탭도 받는다.
    case wifiAndTethering
    /// 시험할 때만 쓴다.
    case anywhere
}

struct ServerConfiguration: Equatable {
    var port: UInt16 = 7890
    var code: String
    var entrance = Entrance.wifi
    /// 시험할 때만 푼다.
    var cellularOnly = true
    /// 셀룰러로 여길 인터페이스. 셀룰러가 없는 Mac에서 시험할 때만 정한다.
    var cellularAlias: String?
}

/// 화면에 보여 줄 서버의 현재 모습.
struct ServerStatus: Equatable {
    enum Listener: Equatable {
        case stopped
        /// 탭과 이어진 네트워크가 없다.
        case noLink
        /// 이어지기는 했지만 DHCP 주소를 받지 못해 스스로 정한 169.254.x.x만 있다.
        case noAddress
        case opening
        case open
        case failed(POSIXErrorCode?)
    }

    enum Cellular {
        case available
        /// 시스템이 주는 길은 통하지 않지만, 직접 찾은 셀룰러 인터페이스로 답을 받았다.
        case detour
        /// 시스템은 길이 있다는데 아무도 답하지 않는다.
        case silent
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
    var linkAddress: String?
    /// Wi-Fi가 아닌 길로 오는 탭도 받는다.
    var acceptsTethering = false
    var cellular = Cellular.unavailable
    /// 다른 VPN 앱이 켜져 있다.
    var hasVpn = false
    var tablet = Tablet.absent
    var connections = 0
    var up = 0
    var down = 0
    var upPerSecond = 0
    var downPerSecond = 0
}
