import Foundation

/// 연결되어 있던 탭과 이어진 길이 사라졌는지 본다. 다른 Wi-Fi로 옮겨 간 것도 탭과 끊긴 것으로 본다.
struct TabletWatch {
    private(set) var isLost = false
    /// 탭이 연결되어 있을 때 이 iPhone의 주소. 케이블로 온 탭은 주소와 상관이 없어 적지 않는다.
    private var address: String?

    mutating func see(_ status: ServerStatus) {
        if status.tablet == .connected { address = status.isOnCable ? nil : status.linkAddress }
        isLost = address != nil && status.linkAddress != address
    }
}
