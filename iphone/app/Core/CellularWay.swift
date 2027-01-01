import Network

/// 셀룰러로만 나가는 한 가지 방법.
struct CellularWay {
    /// nil이면 시스템이 고르는 셀룰러 길이다.
    var interface: NWInterface?

    static let system = CellularWay()

    var name: String { interface?.name ?? "시스템" }

    func apply(to parameters: NWParameters) {
        if let interface {
            parameters.requiredInterface = interface
        } else {
            parameters.requiredInterfaceType = .cellular
        }
    }
}
