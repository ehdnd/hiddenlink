import Foundation

/// 탭이 들어올 수 있는 길.
enum Entrance {
    /// Wi-Fi와 케이블. 케이블로 이 앱의 포트에 바로 들어오는 접속은 iOS가 이 iPhone 안에서 대신 걸어 주므로
    /// 127.0.0.1에서 온 것으로 보이고, 이 iPhone에 주소가 없어도 온다.
    case wifiAndCable
    /// USB나 블루투스로 개인용 핫스팟 또는 테더링을 나누는 사이인 탭도 받는다.
    case tethering
    /// 시험할 때만 쓴다.
    case anywhere

    /// peer에서 온 접속을 받을지. subnets는 지금 탭과 이어진 대역이다. 셀룰러로 들어온 접속은 여기서 걸러진다.
    func welcomes(_ peer: [UInt8]?, in subnets: [Subnet]) -> Bool {
        guard self != .anywhere else { return true }
        guard let peer else { return false }
        return subnets.ownAddress(facing: peer) != nil || Subnet.loopback.contains(peer)
    }
}

struct ServerConfiguration: Equatable {
    var port: UInt16 = 7890
    var code: String
    var entrance = Entrance.wifiAndCable
    /// 시험할 때만 푼다.
    var cellularOnly = true
    /// 셀룰러로 여길 인터페이스. 셀룰러가 없는 Mac에서 시험할 때만 정한다.
    var cellularAlias: String?
    /// 그 인터페이스를 시스템이 권한 것으로 여길지.
    var isAliasOffered = false
    /// 이것만 탭과 이어진 인터페이스로 여긴다. 시험할 때만 정한다.
    var linkAlias: String?
}

/// 화면에 보여 줄 서버의 현재 모습.
struct ServerStatus: Equatable {
    enum Listener: Equatable {
        case stopped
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
    /// Wi-Fi 주소. 없어도 케이블로는 받는다.
    var linkAddress: String?
    /// Wi-Fi에 이어지기는 했지만 DHCP 주소를 받지 못해 스스로 정한 169.254.x.x만 있다.
    var isSelfAssigned = false
    var entrance = Entrance.wifiAndCable
    /// 탭이 들어올 수 있는 이 iPhone의 주소들과, 그 가운데 탭이 들어와 있는 것들. 케이블로 온 탭은 주소와 상관이 없다.
    var addresses: Set<[UInt8]> = []
    var arrivals: Set<[UInt8]> = []
    /// 탭이 케이블로만 들어와 있다. 이 iPhone의 주소가 바뀌어도 끊기지 않는다.
    var isOnCable = false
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
