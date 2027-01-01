import Network

/// 셀룰러로만 나가는 한 가지 방법.
enum CellularWay: Hashable {
    /// 시스템이 맨 먼저 권하는 인터페이스에 묶는다.
    case offered(NWInterface)
    /// 어느 셀룰러로 나갈지 시스템이 연결마다 고르게 한다.
    ///
    /// 탭의 Wi-Fi가 기본 네트워크인 동안에는 IPv4 주소로 나가지 못할 때가 있다. IPv6만 주는 통신사의 주소 변환 대역을 그 통신사에
    /// 물어보지 않기 때문인 듯하다. macOS에서는 종류로만 고른 연결이 그랬고, 인터페이스에 묶은 연결은 물어보았다.
    case system
    /// 직접 찾은 인터페이스에 묶는다.
    case found(NWInterface)

    var interface: NWInterface? {
        switch self {
        case .offered(let interface), .found(let interface): return interface
        case .system: return nil
        }
    }

    func apply(to parameters: NWParameters) {
        if let interface {
            parameters.requiredInterface = interface
        } else {
            parameters.requiredInterfaceType = .cellular
        }
    }
}
