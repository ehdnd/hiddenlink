import Foundation

/// 연결되어 있던 탭과 이어진 길이 사라졌는지 본다. 다른 Wi-Fi로 옮겨 간 것도 탭과 끊긴 것으로 본다.
struct TabletWatch {
    /// 탭을 잃은 길. 잃지 않았으면 nil.
    private(set) var lost: TabletWay?
    /// 탭이 연결되어 있던 길과 그때 이 iPhone의 주소.
    private var way: TabletWay?
    private var address: String?

    mutating func see(_ status: ServerStatus) {
        if status.tablet == .connected {
            (way, address) = (status.way, status.linkAddress)
        } else if way == .airDrop && status.airDrop == .off {
            way = nil  // 사용자가 껐다.
        }
        switch way {
        case .network: lost = address != nil && status.linkAddress != address ? .network : nil
        case .airDrop: lost = status.airDrop == .open ? nil : .airDrop
        case .cable, nil: lost = nil  // 케이블은 뽑혀도 알 수 없다.
        }
    }
}
