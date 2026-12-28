import Foundation

/// 탭이 들어올 수 있는 길.
enum Entrance {
    case wifi
    /// USB나 블루투스로 개인용 핫스팟 또는 테더링을 나누는 사이인 탭도 받는다. 케이블로 이 앱의 포트에 바로 들어오는 탭도 받는다.
    /// 그런 접속은 iOS가 이 iPhone 안에서 대신 걸어 주므로 127.0.0.1에서 온 것으로 보이고, 이 iPhone에 주소가 없어도 온다.
    case wifiAndTethering
    /// 시험할 때만 쓴다.
    case anywhere

    /// peer에서 온 접속을 받을지. subnets는 지금 탭과 이어진 대역이다. 셀룰러로 들어온 접속은 여기서 걸러진다.
    func welcomes(_ peer: [UInt8]?, in subnets: [Subnet]) -> Bool {
        guard self != .anywhere else { return true }
        guard let peer else { return false }
        return subnets.contains { $0.contains(peer) } || self == .wifiAndTethering && Subnet.loopback.contains(peer)
    }
}

/// 탭이 들어온 길.
enum TabletWay {
    /// Wi-Fi나 개인용 핫스팟. 이 iPhone의 주소가 바뀌면 끊긴다.
    case network
    case cable
    /// 이 iPhone이 탭에 걸어 둔 연결.
    case airDrop
}

struct ServerConfiguration: Equatable {
    var port: UInt16 = 7890
    var code: String
    var entrance = Entrance.wifi
    /// 에어드롭 통로로 이을 탭.
    var tablet: PairedTablet?
    /// 시험할 때만 푼다.
    var cellularOnly = true
    /// 셀룰러로 여길 인터페이스. 셀룰러가 없는 Mac에서 시험할 때만 정한다.
    var cellularAlias: String?
    /// 이것만 탭과 이어진 인터페이스로 여긴다. 시험할 때만 정한다.
    var linkAlias: String?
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

    /// 에어드롭 통로로 탭과 잇는 일이 어디까지 왔는지.
    enum AirDrop {
        case off
        case searching
        /// 어디에 걸지는 알지만 아직 이어지지 않았다.
        case connecting
        case open
        /// 찾은 탭이 짝이 아니다.
        case refused
        /// 설정에서 이 앱의 로컬 네트워크 사용을 껐다.
        case denied
    }

    var listener = Listener.stopped
    var port: UInt16 = 0
    var linkAddress: String?
    /// Wi-Fi가 아닌 길로 오는 탭도 받는다.
    var acceptsTethering = false
    var airDrop = AirDrop.off
    /// 에어드롭 통로로 이어져 있다는 것을 확인한 횟수. 방금 늘었으면 지금 정말 이어져 있다.
    var airDropProofs = 0
    var cellular = Cellular.unavailable
    /// 다른 VPN 앱이 켜져 있다.
    var hasVpn = false
    var tablet = Tablet.absent
    /// 연결된 탭이 들어와 있는 길. 여럿이면 가장 쉽게 끊기는 길이다.
    var way: TabletWay?
    var connections = 0
    var up = 0
    var down = 0
    var upPerSecond = 0
    var downPerSecond = 0
}
