import Foundation

/// 첫 화면에 보일 것. 상태 한 줄, 할 일 한 줄, 버튼이다.
struct Glance: Equatable {
    enum Action: Hashable {
        case turnOn, turnOff, openSettings, makeNewCode, check, useCable, useWifiOnly

        var title: String {
            switch self {
            case .turnOn: return "켜기"
            case .turnOff: return "끄기"
            case .openSettings: return "설정 열기"
            case .makeNewCode: return "코드 새로 만들기"
            case .check: return "셀룰러 검사하기"
            case .useCable: return "케이블로"
            case .useWifiOnly: return "Wi-Fi로만"
            }
        }
    }

    var cord: Cord
    var title: String
    var detail: String?
    /// title 자리에 코드를 크게 보여 준다.
    var showsCode = false
    /// 끄기는 늘 맨 앞이다. 상태가 바뀌는 순간 누르려던 자리에 끄기가 들어오지 않게 한다.
    var actions: [Action]
}

/// 서버는 모르고 앱이 아는 것.
struct Surroundings: Equatable {
    /// 태블릿이 Wi-Fi로 한 번이라도 연결된 적이 있다.
    var hasLinked = false
    /// 막 켜서 셀룰러를 아직 다 보지 못했다.
    var isSettling = false
    /// 방금 코드를 새로 만들었고 태블릿은 아직 모른다.
    var hasFreshCode = false
    /// false면 화면을 떠나는 순간 iOS가 서버를 멈출 수 있다.
    var worksInBackground = true
}

extension ServerStatus {
    func glance(in surroundings: Surroundings) -> Glance {
        var glance = plainGlance(surroundings)
        if listener != .stopped && !surroundings.worksInBackground {
            glance.detail = [glance.detail, "통화가 끝날 때까지 이 화면 켜 두기"].compactMap { $0 }.joined(separator: "\n")
        }
        return glance
    }

    private func plainGlance(_ surroundings: Surroundings) -> Glance {
        switch listener {
        case .stopped:
            return Glance(cord: .loose, title: "꺼짐", actions: [.turnOn])
        case .opening:
            return Glance(cord: .ready, title: "켜는 중", actions: [.turnOff])
        case .noLink:
            return waiting(surroundings)
        case .noAddress:
            return Glance(cord: .loose, title: "Wi-Fi 주소 없음", detail: "Wi-Fi 껐다 켜기", actions: [.turnOff])
        case .failed(.EADDRINUSE):
            return Glance(cord: .loose, title: "다른 앱과 포트 겹침", detail: "a-Shell이나 프록시 앱 종료", actions: [.turnOff])
        case .failed:
            return Glance(cord: .loose, title: "태블릿을 받을 수 없음", detail: "Wi-Fi 껐다 켜기", actions: [.turnOff])
        case .open:
            // 태블릿이 코드를 묻고 있으면 셀룰러에 문제가 있어도 코드부터 보여 준다.
            return codeGlance(surroundings) ?? cellularGlance(surroundings)
                ?? (tablet == .connected ? Glance(cord: .whole, title: "연결됨", actions: [.turnOff]) : waiting(surroundings))
        }
    }

    private func waiting(_ surroundings: Surroundings) -> Glance {
        var glance = Glance(cord: .ready, title: "태블릿 기다리는 중", actions: [.turnOff, .useCable])
        if acceptsTethering {
            // 이 iPhone은 케이블이 꽂혔는지 모른다. 받을 준비가 되었다고만 한다.
            glance.detail = linkAddress == nil ? "케이블만 받음" : "케이블도 받음"
            glance.actions = [.turnOff, .useWifiOnly]
        } else if !surroundings.hasLinked {
            // 집 Wi-Fi에 붙어 있어도 태블릿의 Wi-Fi인지는 알 수 없다. 이어 본 적이 없으면 언제나 안내한다.
            glance.title = "태블릿 QR 스캔"
            glance.detail = "개인용 핫스팟 끄고 카메라로"
        } else if listener == .noLink {
            // 태블릿을 끄면 숨김 Wi-Fi도 사라진다. 매일 있는 일이라 다시 설정하라고 하지 않는다.
            glance.detail = "태블릿 Wi-Fi 없음"
        }
        return glance
    }

    private func codeGlance(_ surroundings: Surroundings) -> Glance? {
        let asking = Glance(cord: .most, title: "", detail: "태블릿에 입력", showsCode: true, actions: [.turnOff])
        switch tablet {
        case .withoutCode:
            return asking
        case .wrongCode where surroundings.hasFreshCode, .absent where surroundings.hasFreshCode:
            // 태블릿은 끊긴 뒤 옛 코드로 다시 와 본다. 아직 넣지 않은 것을 틀렸다고 하지 않는다.
            return asking
        case .wrongCode:
            return Glance(cord: .most, title: "", detail: "틀림, 다시 입력", showsCode: true, actions: [.turnOff])
        case .tooManyWrongCodes:
            return Glance(cord: .ready, title: "여러 번 틀림", actions: [.turnOff, .makeNewCode])
        case .absent, .connected:
            return nil
        }
    }

    private func cellularGlance(_ surroundings: Surroundings) -> Glance? {
        let cord = tablet == .connected ? Cord.most : .ready
        switch cellular {
        case .available, .detour:
            return nil
        case .denied:
            return Glance(cord: cord, title: "이 앱의 셀룰러 꺼짐", actions: [.turnOff, .openSettings])
        case .unavailable, .silent:
            if surroundings.isSettling { return Glance(cord: .ready, title: "켜는 중", actions: [.turnOff]) }
            if cellular == .silent {
                return Glance(cord: cord, title: "셀룰러 응답 없음", detail: "신호 확인", actions: [.turnOff, .check])
            }
            return Glance(cord: cord, title: "셀룰러 없음", detail: "셀룰러 데이터, 에어플레인 모드\(hasVpn ? ", VPN" : "") 확인",
                          actions: [.turnOff, .check])
        }
    }

    // MARK: 설정 화면

    var linkText: String {
        linkAddress ?? (acceptsTethering ? "케이블만" : "없음")
    }

    var cellularText: String {
        switch cellular {
        case .available: return "사용 가능"
        case .detour: return "직접 찾아서 사용"
        case .silent: return "응답 없음"
        case .unavailable: return "없음"
        case .denied: return "이 앱에서 꺼짐"
        }
    }

    var downText: String { Traffic.text(bytes: downPerSecond) + "/초" }
    var upText: String { Traffic.text(bytes: upPerSecond) + "/초" }
}

/// 화면을 찍어 볼 때만 쓰는 상태. 실행 인자 -show로 고른다.
struct Sample {
    var status = ServerStatus()
    var surroundings = Surroundings()

    init?(_ name: String) {
        status.listener = .open
        status.linkAddress = "192.168.49.23"
        status.cellular = .available
        surroundings.hasLinked = true
        switch name {
        case "off": status.listener = .stopped
        case "first":
            surroundings.hasLinked = false
        case "waiting": break
        case "gone": status.listener = .noLink
        case "cable": status.acceptsTethering = true
        case "code": status.tablet = .withoutCode
        case "wrong": status.tablet = .wrongCode
        case "blocked": status.tablet = .tooManyWrongCodes
        case "denied": status.cellular = .denied
        case "vpn":
            status.cellular = .unavailable
            status.hasVpn = true
        case "silent":
            status.cellular = .silent
        case "connected":
            status.tablet = .connected
            status.downPerSecond = 3_400_000
            status.upPerSecond = 120_000
        case "call":
            status.tablet = .connected
            surroundings.worksInBackground = false
        default: return nil
        }
    }
}
