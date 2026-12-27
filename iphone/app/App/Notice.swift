import Foundation
import UserNotifications

/// 화면을 보고 있지 않을 때 사용자가 할 일이 생기면 알린다.
enum Notice: String {
    case tabletLost
    case suspended

    static func askPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func post(after delay: TimeInterval) {
        let content = UNMutableNotificationContent()
        switch self {
        case .tabletLost:
            content.title = "탭과 연결이 끊겼습니다"
            content.body = "설정 > Wi-Fi에서 탭의 숨김 Wi-Fi에 다시 연결해 주세요. USB나 블루투스로 쓰고 있었다면 그 연결을 봐 주세요."
        case .suspended:
            content.title = "히든링크가 멈췄습니다"
            content.body = "이 알림을 눌러 앱을 열면 다시 작동합니다."
        }
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
        let request = UNNotificationRequest(identifier: rawValue, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request)
    }

    func withdraw() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [rawValue])
        center.removeDeliveredNotifications(withIdentifiers: [rawValue])
    }
}
