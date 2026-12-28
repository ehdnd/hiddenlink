package app.hiddenlink.tab;

import java.util.List;

/**
 * 화면과 알림이 보는 전체 상태. 바뀔 때마다 새 객체를 만든다.
 *
 * @param nets      탭이 만든 Wi-Fi. 비어 있으면 아직 켜지지 않은 것이다. 에어드롭 통로를 쓰면 늘 비어 있다.
 * @param otherWifi 사용자에게 알릴, 탭의 일반 Wi-Fi. 붙어 있는 동안의 접속 시간과 통신이 탭의 Wi-Fi 사용량에 남는다.
 * @param vpn       탭의 모든 앱이 이 연결로 나가고 있는가
 * @param problem   연결이 멈춘 이유. 사용자가 멈췄거나 잘 돌고 있으면 null.
 */
record LinkStatus(Wifi wifi, List<Net> nets, OtherWifi otherWifi, PhoneState phone, boolean vpn,
                  SpeedMeter.Speed speed, Problem problem) {

    enum Wifi {
        OFF, STARTING,
        /** 이 앱이 켰고, 이름이 숨겨진 것을 확인했다. */
        HIDDEN,
        /** 탭 설정이나 다른 앱에서 켠 핫스팟을 쓴다. */
        EXTERNAL,
        /** 에어드롭 통로를 쓰는데, 통로에 필요한 탭의 Wi-Fi나 블루투스가 꺼져 있다. */
        AIR_OFF,
        /** 에어드롭 통로가 열리기를 기다린다. */
        AIR_WAITING,
        /** 에어드롭 통로가 열려 있다. */
        AIR_OPEN
    }

    enum OtherWifi {
        NONE,
        /** 연결 중인데 일반 Wi-Fi에도 붙어 있다. */
        CONNECTED,
        /** 연결이 끝났는데 탭의 Wi-Fi가 켜져 있다. 숨김 Wi-Fi가 꺼지면 저장해 둔 Wi-Fi에 저절로 다시 붙는다. */
        LEFT_ON
    }

    /** 전체 상태를 한마디로 줄인 것. */
    enum Headline {
        STOPPED, FAILED, WIFI_STARTING, HOTSPOT_OFF, AIR_OFF, AIR_WAITING, SEARCHING,
        CODE_NEEDED, CHECKING_CODE, NO_CELLULAR, CONNECTING, CONNECTED, LOST
    }

    /** 단계 카드 하나의 표시 상태. */
    enum Step { OFF, WORKING, DONE, NEEDS_USER }

    static final LinkStatus STOPPED = stoppedBy(null);

    static LinkStatus stoppedBy(Problem problem) {
        return new LinkStatus(Wifi.OFF, List.of(), OtherWifi.NONE, PhoneState.IDLE, false,
                SpeedMeter.Speed.ZERO, problem);
    }

    /** 멈춰 있는 동안 멈춘 이유만 바꾼다. null이면 이유를 지운다. */
    LinkStatus withProblem(Problem newProblem) {
        return new LinkStatus(wifi, nets, otherWifi, phone, vpn, speed, newProblem);
    }

    LinkStatus withWifi(Wifi newWifi) {
        return new LinkStatus(newWifi, nets, otherWifi, phone, vpn, speed, problem);
    }

    LinkStatus withNets(List<Net> newNets) {
        return new LinkStatus(wifi, newNets, otherWifi, phone, vpn, speed, problem);
    }

    LinkStatus withOtherWifi(OtherWifi newOtherWifi) {
        return new LinkStatus(wifi, nets, newOtherWifi, phone, vpn, speed, problem);
    }

    LinkStatus withPhone(PhoneState newPhone) {
        return new LinkStatus(wifi, nets, otherWifi, newPhone, vpn, speed, problem);
    }

    LinkStatus withVpn(boolean newVpn) {
        return new LinkStatus(wifi, nets, otherWifi, phone, newVpn, speed, problem);
    }

    LinkStatus withSpeed(SpeedMeter.Speed newSpeed) {
        return new LinkStatus(wifi, nets, otherWifi, phone, vpn, newSpeed, problem);
    }

    boolean running() {
        return wifi != Wifi.OFF;
    }

    /** 탭이 만든 Wi-Fi가 아니라 에어드롭 통로로 잇는가. */
    boolean overAir() {
        return wifi == Wifi.AIR_OFF || wifi == Wifi.AIR_WAITING || wifi == Wifi.AIR_OPEN;
    }

    /** 쓰던 에어드롭 통로로 아이폰이 더는 오지 않는가. 통로는 대개 사용자가 다시 열어야 돌아온다. */
    boolean lostOverAir() {
        return overAir() && vpn && !phoneFound();
    }

    /** 아이폰의 히든링크와 이야기가 되고 있는가. 코드가 아직 맞지 않아도 찾은 것이다. */
    boolean phoneFound() {
        return switch (headline()) {
            case CODE_NEEDED, CHECKING_CODE, NO_CELLULAR, CONNECTING, CONNECTED -> true;
            default -> false;
        };
    }

    Headline headline() {
        if (!running()) {
            return problem == null ? Headline.STOPPED : Headline.FAILED;
        }
        if (wifi == Wifi.STARTING) {
            return Headline.WIFI_STARTING;
        }
        if (wifi == Wifi.AIR_OFF) {
            return Headline.AIR_OFF;
        }
        if (wifi == Wifi.AIR_WAITING) {
            return Headline.AIR_WAITING;
        }
        if (nets.isEmpty() && wifi != Wifi.AIR_OPEN) {
            return wifi == Wifi.EXTERNAL ? Headline.HOTSPOT_OFF : Headline.WIFI_STARTING;
        }
        return switch (phone.kind()) {
            case IDLE, SEARCHING -> vpn ? Headline.LOST : Headline.SEARCHING;
            case AUTH_FAILED -> Headline.CODE_NEEDED;
            case CHECKING_CODE -> Headline.CHECKING_CODE;
            case NO_INTERNET -> Headline.NO_CELLULAR;
            case UP -> vpn ? Headline.CONNECTED : Headline.CONNECTING;
        };
    }

    Step wifiStep() {
        return switch (headline()) {
            case STOPPED, FAILED -> Step.OFF;
            case WIFI_STARTING, AIR_WAITING -> Step.WORKING;
            case HOTSPOT_OFF, AIR_OFF -> Step.NEEDS_USER;
            default -> Step.DONE;
        };
    }

    Step phoneStep() {
        return switch (headline()) {
            case STOPPED, FAILED, WIFI_STARTING, HOTSPOT_OFF, AIR_OFF, AIR_WAITING -> Step.OFF;
            case SEARCHING, CHECKING_CODE, LOST -> Step.WORKING;
            case CODE_NEEDED, NO_CELLULAR -> Step.NEEDS_USER;
            case CONNECTING, CONNECTED -> Step.DONE;
        };
    }

    Step internetStep() {
        return switch (headline()) {
            case CONNECTING -> Step.WORKING;
            case CONNECTED -> Step.DONE;
            default -> Step.OFF;
        };
    }
}
