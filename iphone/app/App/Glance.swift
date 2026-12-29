import Foundation

/// 첫 화면에 보일 것. 상태 한 줄, 할 일 한 줄, 버튼이다.
struct Glance: Equatable {
    enum Action: Hashable {
        case turnOn, turnOff, openSettings, makeNewCode, check, useCable

        var title: String {
            switch self {
            case .turnOn: return "켜기"
            case .turnOff: return "끄기"
            case .openSettings: return "설정 열기"
            case .makeNewCode: return "코드 새로 만들기"
            case .check: return "셀룰러 검사하기"
            case .useCable: return "케이블로"
            }
        }
    }

    var cord: Cord
    var title: String
    var detail: String?
    /// title 자리에 코드를 크게 보여 준다.
    var showsCode = false
    /// 맨 앞에 있는 것이 지금 할 일이다.
    var actions: [Action]
}

/// 서버는 모르고 앱이 아는 것.
struct Surroundings: Equatable {
    /// 태블릿이 한 번이라도 연결된 적이 있다.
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
        if listener != .stopped && !surroundings.worksInBackground && glance.detail == nil {
            glance.detail = "이 화면 켜 두기"
        }
        return glance
    }

    private func plainGlance(_ surroundings: Surroundings) -> Glance {
        let waiting = Glance(cord: .half, title: "태블릿 기다리는 중", actions: acceptsTethering ? [.turnOff] : [.turnOff, .useCable])
        switch listener {
        case .stopped:
            return Glance(cord: .loose, title: "꺼짐", actions: [.turnOn])
        case .opening:
            return Glance(cord: .half, title: "켜는 중", actions: [.turnOff])
        case .noLink where surroundings.hasLinked:
            // 태블릿을 끄면 숨김 Wi-Fi도 사라진다. 매일 있는 일이라 다시 설정하라고 하지 않는다.
            return waiting
        case .noLink:
            return Glance(cord: .loose, title: "태블릿 QR 스캔", detail: "개인용 핫스팟 끄고 카메라로", actions: [.turnOff, .useCable])
        case .noAddress:
            return Glance(cord: .loose, title: "Wi-Fi 주소 없음", detail: "Wi-Fi 껐다 켜기", actions: [.turnOff])
        case .failed(.EADDRINUSE):
            return Glance(cord: .loose, title: "a-Shell과 겹침", detail: "a-Shell 종료하기", actions: [.turnOff])
        case .failed:
            return Glance(cord: .loose, title: "태블릿을 받을 수 없음", detail: "Wi-Fi 껐다 켜기", actions: [.turnOff])
        case .open:
            // 태블릿이 코드를 묻고 있으면 셀룰러에 문제가 있어도 코드부터 보여 준다.
            return codeGlance(surroundings) ?? cellularGlance(surroundings)
                ?? (tablet == .connected ? Glance(cord: .whole, title: "연결됨", actions: [.turnOff]) : waiting)
        }
    }

    private func codeGlance(_ surroundings: Surroundings) -> Glance? {
        switch tablet {
        case .withoutCode:
            return Glance(cord: .most, title: "", detail: "태블릿에 입력", showsCode: true, actions: [.turnOff])
        case .wrongCode:
            return Glance(cord: .most, title: "", detail: "틀림, 다시 입력", showsCode: true, actions: [.turnOff])
        case .tooManyWrongCodes:
            return Glance(cord: .half, title: "여러 번 틀림", actions: [.makeNewCode, .turnOff])
        case .absent where surroundings.hasFreshCode:
            return Glance(cord: .half, title: "", detail: "태블릿에 입력", showsCode: true, actions: [.turnOff])
        case .absent, .connected:
            return nil
        }
    }

    private func cellularGlance(_ surroundings: Surroundings) -> Glance? {
        let cord = tablet == .connected ? Cord.most : .half
        switch cellular {
        case .available, .detour:
            return nil
        case .denied:
            return Glance(cord: cord, title: "이 앱의 셀룰러 꺼짐", actions: [.openSettings, .turnOff])
        case .unavailable, .silent:
            if surroundings.isSettling { return Glance(cord: .half, title: "켜는 중", actions: [.turnOff]) }
            return Glance(cord: cord, title: cellular == .silent ? "셀룰러 응답 없음" : "셀룰러 없음",
                          detail: cellular == .unavailable && hasVpn ? "VPN 끄기" : nil, actions: [.check, .turnOff])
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
            status.listener = .noLink
            surroundings.hasLinked = false
        case "waiting": break
        case "cable": status.acceptsTethering = true
        case "code": status.tablet = .withoutCode
        case "wrong": status.tablet = .wrongCode
        case "blocked": status.tablet = .tooManyWrongCodes
        case "denied": status.cellular = .denied
        case "vpn":
            status.cellular = .unavailable
            status.hasVpn = true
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
