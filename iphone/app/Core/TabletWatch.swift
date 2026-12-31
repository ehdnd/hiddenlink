import Foundation

/// 연결되어 있던 탭과 이어진 길이 사라졌는지 본다. 다른 Wi-Fi로 옮겨 간 것도 탭과 끊긴 것으로 본다.
struct TabletWatch {
    private(set) var isLost = false
    /// 마지막으로 연결되어 있을 때 탭이 들어와 있던 주소들.
    private var arrivals: Set<[UInt8]> = []

    mutating func see(_ status: ServerStatus) {
        if status.tablet == .connected { arrivals = status.arrivals }
        isLost = !arrivals.isEmpty && arrivals.isDisjoint(with: status.addresses)
    }
}
