import Foundation

/// 서버 상태를 화면에 쓸 말로 옮긴다. 문제가 있으면 사용자가 다음에 할 일을 말한다.
struct StatusSummary: Equatable {
    enum Mood {
        case off, waiting, problem, good
    }

    var mood: Mood
    var title: String
    var advice: String
}

extension ServerStatus {
    var summary: StatusSummary {
        // 에어드롭 통로로 이을 때는 Wi-Fi가 없어도 된다.
        if airDrop != .off { return openSummary }
        switch listener {
        case .stopped:
            return StatusSummary(mood: .off, title: "꺼져 있습니다",
                                 advice: "켜면 탭이 이 iPhone의 셀룰러 데이터로 인터넷을 씁니다.")
        case .noLink:
            return StatusSummary(mood: .problem, title: "탭의 Wi-Fi에 연결되어 있지 않습니다",
                                 advice: "탭 앱에 나온 QR 코드를 iPhone 카메라로 찍어 연결해 주세요.")
        case .noAddress:
            return StatusSummary(mood: .problem, title: "Wi-Fi 주소를 받지 못했습니다",
                                 advice: "Wi-Fi를 껐다 켜 주세요. 그래도 안 되면 탭 앱에서 ‘Wi-Fi에는 연결됐는데 찾지 못하나요?’를 누르고 안내를 따라 주세요.")
        case .opening:
            return StatusSummary(mood: .waiting, title: "준비하고 있습니다",
                                 advice: "잠시만 기다려 주세요.")
        case .failed(.EADDRINUSE):
            return StatusSummary(mood: .problem, title: "다른 앱이 같은 포트를 쓰고 있습니다",
                                 advice: "a-Shell에서 히든링크를 실행해 두었다면 종료해 주세요. 자동으로 다시 시도합니다.")
        case .failed:
            return StatusSummary(mood: .problem, title: "탭의 연결을 받을 수 없습니다",
                                 advice: "iPhone의 Wi-Fi를 껐다 켜 주세요. 자동으로 다시 시도합니다.")
        case .open:
            return openSummary
        }
    }

    private var openSummary: StatusSummary {
        switch (cellular, tablet) {
        case (.denied, _):
            return StatusSummary(mood: .problem, title: "이 앱의 셀룰러 사용이 꺼져 있습니다",
                                 advice: "아래 ‘설정 열기’를 눌러 ‘셀룰러 데이터’를 켜 주세요.")
        case (.unavailable, _) where hasVpn:
            return StatusSummary(mood: .problem, title: "셀룰러 인터넷이 없습니다",
                                 advice: "에어플레인 모드가 꺼져 있고 설정 > 셀룰러에서 ‘셀룰러 데이터’가 켜져 있는지 봐 주세요. VPN도 켜져 있으니 SideStore용 VPN이나 광고 차단 앱을 꺼 주세요. 그래도 안 되면 아래 ‘셀룰러 검사하기’를 눌러 주세요.")
        case (.unavailable, _):
            return StatusSummary(mood: .problem, title: "셀룰러 인터넷이 없습니다",
                                 advice: "에어플레인 모드를 끄고 설정 > 셀룰러에서 ‘셀룰러 데이터’를 켜 주세요. 앱 목록에 ‘히든링크’가 있으면 그것도 켜 주세요. 없거나 이미 켜져 있으면 아래 ‘셀룰러 검사하기’를 눌러 주세요.")
        case (.silent, _):
            return StatusSummary(mood: .problem, title: "셀룰러에서 아무 답이 없습니다",
                                 advice: "신호가 잡히는지, 다른 앱은 셀룰러로 되는지 봐 주세요. 다른 앱이 된다면 아래 ‘셀룰러 검사하기’를 눌러 주세요.")
        case (_, .absent) where airDrop != .off:
            return airDropSummary
        case (_, .absent) where acceptsTethering && linkAddress == nil:
            return StatusSummary(mood: .waiting, title: "케이블로 연결할 탭을 기다리고 있습니다",
                                 advice: "케이블을 지원하는 탭 앱에서 연결을 시작해 주세요. Wi-Fi로 쓸 때는 iPhone을 탭의 Wi-Fi에 연결해 주세요.")
        case (_, .absent) where acceptsTethering:
            return StatusSummary(mood: .waiting, title: "탭을 기다리고 있습니다",
                                 advice: "탭 앱에서 연결을 시작해 주세요. 케이블로 이은 탭은 그대로 연결됩니다. Wi-Fi로 쓸 때는 iPhone이 탭의 Wi-Fi에 연결되어 있어야 합니다.")
        case (_, .absent):
            return StatusSummary(mood: .waiting, title: "탭을 기다리고 있습니다",
                                 advice: "탭 앱에서 ‘연결 시작’을 눌러 주세요. 그래도 연결되지 않으면 iPhone이 탭의 Wi-Fi에 연결되어 있는지 확인해 주세요.")
        case (_, .withoutCode):
            return StatusSummary(mood: .waiting, title: "탭을 찾았습니다",
                                 advice: "아래 여섯 자리 숫자를 탭 앱에 입력해 주세요.")
        case (_, .tooManyWrongCodes):
            return StatusSummary(mood: .problem, title: "틀린 코드가 너무 많이 들어왔습니다",
                                 advice: "아래 ‘코드 새로 만들기’를 누르고 새 숫자를 탭 앱에 입력해 주세요.")
        case (_, .wrongCode):
            return StatusSummary(mood: .problem, title: "탭에 입력한 코드가 다릅니다",
                                 advice: "아래 여섯 자리 숫자를 탭 앱에 다시 입력해 주세요.")
        case (_, .connected) where way == .airDrop:
            return StatusSummary(mood: .good, title: "탭이 연결되었습니다",
                                 advice: "화면을 꺼도 이어지도록 만들었습니다. 끊기면 아래 ‘에어드롭 창 열기’를 다시 눌러 주세요. 앱을 위로 밀어 종료하지는 말아 주세요.")
        case (_, .connected):
            return StatusSummary(mood: .good, title: "탭이 연결되었습니다",
                                 advice: "화면을 꺼도 이어지도록 만들었습니다. 끊기면 아래 ‘화면 켜두기’를 켜 주세요. 앱을 위로 밀어 종료하지는 말아 주세요.")
        }
    }

    private var airDropSummary: StatusSummary {
        switch airDrop {
        case .off, .searching:
            return StatusSummary(mood: .waiting, title: "탭을 찾고 있습니다",
                                 advice: "탭 앱에서 연결을 시작하고, 아래 ‘에어드롭 창 열기’를 눌러 AirDrop을 고른 채 기다려 주세요. 연결되면 창이 저절로 닫힙니다. 탭의 Wi-Fi로 이을 때는 아래 ‘에어드롭 통로로 연결’을 꺼 주세요.")
        case .connecting:
            return StatusSummary(mood: .waiting, title: "탭에 접속하고 있습니다",
                                 advice: "탭의 화면을 켜고 두 기기를 가까이 두어 주세요. 20초가 지나도 그대로면 ‘에어드롭 창 열기’를 누르고 AirDrop을 골라 주세요.")
        case .open:
            return StatusSummary(mood: .waiting, title: "탭에 접속했습니다",
                                 advice: "탭 앱이 인터넷을 열 때까지 잠시 기다려 주세요.")
        case .refused:
            return StatusSummary(mood: .problem, title: "짝을 지은 탭이 아닙니다",
                                 advice: "아래 ‘QR 코드 찍기’를 눌러, 지금 탭 앱에 나온 QR 코드를 다시 찍어 주세요.")
        case .denied:
            return StatusSummary(mood: .problem, title: "로컬 네트워크를 쓸 수 없습니다",
                                 advice: "아래 ‘설정 열기’를 눌러 ‘로컬 네트워크’를 켜 주세요. 거기에 없으면 설정 > 개인정보 보호 및 보안 > 로컬 네트워크에서 ‘히든링크’를 켜 주세요.")
        }
    }

    var airDropText: String {
        switch airDrop {
        case .off: return "꺼짐"
        case .searching: return "탭을 찾는 중"
        case .connecting: return "접속하는 중"
        case .open: return "이어짐"
        case .refused: return "짝이 아닌 탭"
        case .denied: return "로컬 네트워크가 꺼짐"
        }
    }

    var linkText: String {
        linkAddress ?? (acceptsTethering ? "없음, 케이블로만 받음" : "연결 안 됨")
    }

    var cellularText: String {
        switch cellular {
        case .available: return "사용 가능"
        case .detour: return "직접 찾아서 사용"
        case .silent: return "답 없음"
        case .unavailable: return "없음"
        case .denied: return "이 앱에서 꺼져 있음"
        }
    }

    var connectionsText: String {
        "\(connections)개"
    }

    var speedText: String {
        "받기 \(Traffic.text(bytes: downPerSecond))/초, 보내기 \(Traffic.text(bytes: upPerSecond))/초"
    }
}
