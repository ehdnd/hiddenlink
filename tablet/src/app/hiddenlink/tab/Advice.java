package app.hiddenlink.tab;

/**
 * 지금 상태를 사용자에게 알리는 말.
 *
 * @param title       무슨 일인지
 * @param guide       사용자가 다음에 할 일
 * @param action      그 일을 바로 할 수 있는 버튼
 * @param actionFirst 그 버튼부터 눌러야 풀리는가. 아니면 다시 시작해 본 다음에 할 일이다.
 */
record Advice(int title, int guide, Action action, boolean actionFirst) {

    enum Action {
        NONE, ENTER_CODE, OPEN_HOTSPOT_SETTINGS, OPEN_APP_PERMISSIONS, OPEN_VPN_SETTINGS,
        OPEN_OUR_SETTINGS, GET_SYSTEM_PERMISSION, OPEN_WIFI_SETTINGS, OPEN_SHARE_WINDOW
    }

    private static Advice tell(int title, int guide) {
        return new Advice(title, guide, Action.NONE, false);
    }

    private static Advice first(Action action, int title, int guide) {
        return new Advice(title, guide, action, true);
    }

    private static Advice retryOr(Action action, int title, int guide) {
        return new Advice(title, guide, action, false);
    }

    static Advice of(LinkStatus status) {
        return switch (status.headline()) {
            case STOPPED -> tell(R.string.stopped, R.string.stopped_guide);
            case FAILED -> of(status.problem());
            case WIFI_STARTING -> tell(R.string.wifi_starting, R.string.please_wait);
            case HOTSPOT_OFF -> first(Action.OPEN_HOTSPOT_SETTINGS, R.string.hotspot_off,
                    status.vpn() ? R.string.hotspot_lost_guide : R.string.hotspot_off_guide);
            case AIR_OFF -> tell(R.string.air_off, R.string.air_off_guide);
            case AIR_WAITING -> openAirLink(status,
                    status.vpn() ? R.string.air_closed : R.string.air_waiting);
            case SEARCHING -> status.overAir() ? openAirLink(status, R.string.searching)
                    : tell(R.string.searching, R.string.searching_guide);
            case CODE_NEEDED -> first(Action.ENTER_CODE,
                    R.string.code_needed, R.string.code_needed_guide);
            case CHECKING_CODE -> tell(R.string.checking_code, R.string.please_wait);
            case NO_CELLULAR -> tell(R.string.no_cellular, R.string.no_cellular_guide);
            case CONNECTING -> tell(R.string.connecting, R.string.please_wait);
            case CONNECTED -> tell(R.string.connected, R.string.connected_guide);
            case LOST -> status.overAir() ? openAirLink(status, R.string.lost)
                    : tell(R.string.lost, R.string.lost_guide);
        };
    }

    /** 통로가 열려 있어도 아이폰에는 닿지 않는 것일 수 있어서, 아이폰을 기다리는 동안에는 할 일이 늘 같다. */
    private static Advice openAirLink(LinkStatus status, int title) {
        return retryOr(Action.OPEN_SHARE_WINDOW, title,
                status.vpn() ? R.string.air_lost_guide : R.string.air_guide);
    }

    /** 상태와 함께 알릴, 탭의 일반 Wi-Fi 이야기. 없으면 null이다. */
    static Advice of(LinkStatus.OtherWifi otherWifi) {
        return switch (otherWifi) {
            case NONE -> null;
            case CONNECTED -> retryOr(Action.OPEN_WIFI_SETTINGS,
                    R.string.other_wifi, R.string.other_wifi_guide);
            case LEFT_ON -> retryOr(Action.OPEN_WIFI_SETTINGS,
                    R.string.wifi_left_on, R.string.wifi_left_on_guide);
        };
    }

    private static Advice of(Problem problem) {
        return switch (problem) {
            case WIFI_NO_CHANNEL -> retryOr(Action.OPEN_OUR_SETTINGS,
                    R.string.wifi_no_channel, R.string.wifi_no_channel_guide);
            case WIFI_START_FAILED -> retryOr(Action.OPEN_OUR_SETTINGS,
                    R.string.wifi_start_failed, R.string.wifi_start_failed_guide);
            case WIFI_OTHER_HOTSPOT_ON -> first(Action.OPEN_HOTSPOT_SETTINGS,
                    R.string.wifi_other_hotspot_on, R.string.wifi_other_hotspot_on_guide);
            case WIFI_NOT_ALLOWED -> tell(
                    R.string.wifi_not_allowed, R.string.wifi_not_allowed_guide);
            case WIFI_NEEDS_PERMISSION -> first(Action.OPEN_APP_PERMISSIONS,
                    R.string.wifi_needs_permission, R.string.wifi_needs_permission_guide);
            case WIFI_NEEDS_SYSTEM_PERMISSION -> first(Action.GET_SYSTEM_PERMISSION,
                    R.string.wifi_needs_system_permission,
                    R.string.wifi_needs_system_permission_guide);
            case WIFI_UNSUPPORTED -> first(Action.OPEN_OUR_SETTINGS,
                    R.string.wifi_unsupported, R.string.wifi_unsupported_guide);
            case WIFI_NAME_VISIBLE -> first(Action.OPEN_OUR_SETTINGS,
                    R.string.wifi_name_visible, R.string.wifi_name_visible_guide);
            case WIFI_STOPPED -> tell(R.string.wifi_stopped, R.string.wifi_stopped_guide);
            case ENGINE_FAILED -> tell(R.string.engine_failed, R.string.engine_failed_guide);
            case VPN_NEEDS_CONSENT -> retryOr(Action.OPEN_VPN_SETTINGS,
                    R.string.vpn_needs_consent, R.string.vpn_needs_consent_guide);
            case VPN_FAILED -> first(Action.OPEN_VPN_SETTINGS,
                    R.string.vpn_failed, R.string.vpn_failed_guide);
            case VPN_TAKEN_OVER -> retryOr(Action.OPEN_VPN_SETTINGS,
                    R.string.vpn_taken_over, R.string.vpn_taken_over_guide);
        };
    }
}
