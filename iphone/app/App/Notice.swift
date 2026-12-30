import Foundation
import UserNotifications

/// 화면을 보고 있지 않을 때 사용자가 할 일이 생기면 알린다.
enum Notice: String {
    case tabletLost
    case suspended

    static func askPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// 개인용 핫스팟으로도 받고 있으면 둘 가운데 무엇이 끊겼는지 알 수 없다.
    func post(after delay: TimeInterval, acceptsTethering: Bool = false) {
        let content = UNMutableNotificationContent()
        switch self {
        case .tabletLost:
            content.title = "태블릿과 연결 끊김"
            content.body = acceptsTethering ? "Wi-Fi나 개인용 핫스팟 확인" : "Wi-Fi 설정에서 태블릿의 숨김 Wi-Fi에 다시 연결"
        case .suspended:
            content.title = "히든링크 멈춤"
            content.body = "눌러서 다시 켜기"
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
