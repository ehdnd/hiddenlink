import Foundation

/// 첫 화면에 보일 것. 상태 한 줄, 할 일 한 줄, 버튼이다.
struct Glance: Equatable {
    enum Action: Hashable {
        case turnOn, turnOff, openSettings, makeNewCode, check

        var title: String {
            switch self {
            case .turnOn: return "켜기"
            case .turnOff: return "끄기"
            case .openSettings: return "설정 열기"
            case .makeNewCode: return "코드 새로 만들기"
            case .check: return "셀룰러 검사하기"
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
    /// 막 켜서 셀룰러를 아직 다 보지 못했다.
    var isSettling = false
    /// 쓸 수 있던 셀룰러가 막 사라졌다. 바로 돌아올 수도 있어서 아직 말하지 않는다.
    var hasJustLostCellular = false
    /// false면 화면을 떠나는 순간 iOS가 서버를 멈출 수 있다.
    var worksInBackground = true

    /// 한 번 잡혔던 셀룰러이므로 막 켠 때의 기다림도 끝난 것이다. 그대로 두면 켠 직후에 글이 앞뒤로 오간다.
    mutating func loseCellular() {
        isSettling = false
        hasJustLostCellular = true
    }
}

extension ServerStatus {
    func glance(in surroundings: Surroundings) -> Glance {
        var glance = plainGlance(surroundings)
        if listener != .stopped && !surroundings.worksInBackground {
            // 통화 때문일 때가 많지만 아닐 수도 있다. 풀리면 저절로 사라진다.
            glance.detail = [glance.detail, "지금은 이 화면 켜 두기"].compactMap { $0 }.joined(separator: "\n")
        }
        return glance
    }

    private func plainGlance(_ surroundings: Surroundings) -> Glance {
        switch listener {
        case .stopped:
            return Glance(cord: .loose, title: "꺼짐", actions: [.turnOn])
        case .opening:
            return Glance(cord: .ready, title: "켜는 중", actions: [.turnOff])
        case .failed(.EADDRINUSE):
            return Glance(cord: stuck, title: "다른 앱과 포트 겹침", detail: "a-Shell이나 프록시 앱 종료", actions: [.turnOff])
        case .failed:
            return Glance(cord: stuck, title: "태블릿을 받을 수 없음", detail: "껐다 켜기", actions: [.turnOff])
        case .open:
            // 태블릿이 코드를 묻고 있으면 셀룰러에 문제가 있어도 코드부터 보여 준다.
            return codeGlance ?? cellularGlance(surroundings)
                ?? (tablet == .connected ? connected(surroundings) : waiting)
        }
    }

    /// 이 iPhone에서 막혔을 때의 줄. 나머지 두 가닥은 와 있는 태블릿까지 간다.
    private var stuck: Cord { tablet == .absent ? .stuck : .stuckWithTablet }

    /// 처음 설정은 태블릿이 이끈다. 이 iPhone은 케이블이 꽂혔는지도, Wi-Fi가 태블릿의 것인지도 모르므로 이어질 두 길을 늘 말한다.
    private var waiting: Glance {
        Glance(cord: .ready, title: "태블릿 기다리는 중",
               detail: isSelfAssigned ? "Wi-Fi 주소 없음, Wi-Fi 껐다 켜기" : "태블릿 Wi-Fi나 케이블로 연결", actions: [.turnOff])
    }

    /// 이어지면 이 앱을 떠나도 되는지부터 궁금하다. 화면을 꺼도 얼마나 이어지는지는 아직 모르므로 말하지 않는다.
    private func connected(_ surroundings: Surroundings) -> Glance {
        Glance(cord: .whole, title: "연결됨",
               detail: surroundings.worksInBackground ? "다른 앱을 써도 됨, 이 앱을 종료하면 끊김" : nil, actions: [.turnOff])
    }

    private var codeGlance: Glance? {
        switch tablet {
        case .withoutCode, .wrongCode:
            // 맞지 않는 코드가 방금 잘못 넣은 것인지 저장해 둔 옛 것인지는 여기서 알 수 없고, 할 일은 어느 쪽이든 같다.
            // 틀렸다는 말은 코드를 넣는 태블릿이 한다.
            return Glance(cord: .code, title: "", detail: "태블릿에 입력", showsCode: true, actions: [.turnOff])
        case .tooManyWrongCodes:
            return Glance(cord: stuck, title: "여러 번 틀림", actions: [.turnOff, .makeNewCode])
        case .absent, .connected:
            return nil
        }
    }

    private func cellularGlance(_ surroundings: Surroundings) -> Glance? {
        switch cellular {
        case .available, .detour:
            return nil
        case .denied:
            return Glance(cord: stuck, title: "이 앱의 셀룰러 꺼짐", actions: [.turnOff, .openSettings])
        case .unavailable, .silent:
            if surroundings.isSettling { return Glance(cord: .ready, title: "켜는 중", actions: [.turnOff]) }
            if cellular == .silent {
                return Glance(cord: stuck, title: "셀룰러 응답 없음", detail: "신호 확인", actions: [.turnOff, .check])
            }
            if surroundings.hasJustLostCellular { return nil }
            return Glance(cord: stuck, title: "셀룰러 없음", detail: "셀룰러 데이터, 에어플레인 모드\(hasVpn ? ", VPN" : "") 확인",
                          actions: [.turnOff, .check])
        }
    }

    /// 쓸 수 있던 셀룰러가 사라졌다.
    func hasLostCellular(since old: ServerStatus) -> Bool {
        cellular == .unavailable && (old.cellular == .available || old.cellular == .detour)
    }

    // MARK: 설정 화면

    var linkText: String {
        linkAddress ?? "없음"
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
        switch name {
        case "off": status.listener = .stopped
        case "busy": status.listener = .failed(.EADDRINUSE)
        case "waiting": break
        case "noaddress": status.isSelfAssigned = true
        case "code": status.tablet = .withoutCode
        case "blocked": status.tablet = .tooManyWrongCodes
        case "denied": status.cellular = .denied
        case "vpn":
            status.cellular = .unavailable
            status.hasVpn = true
        case "silent":
            status.cellular = .silent
        case "lost":
            status.tablet = .connected
            status.cellular = .unavailable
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
