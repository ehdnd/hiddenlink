package app.hiddenlink.tab;

/** 연결이 멈춘 이유. 사용자에게 보일 설명과 해결 방법은 {@link Advice}에 있다. */
enum Problem {
    WIFI_NO_CHANNEL,
    WIFI_START_FAILED,
    WIFI_OTHER_HOTSPOT_ON,
    WIFI_NOT_ALLOWED,
    WIFI_NEEDS_PERMISSION,
    /** Android 16부터는 시스템 권한 없이 켜면 이름이 보인다. */
    WIFI_NEEDS_SYSTEM_PERMISSION,
    WIFI_UNSUPPORTED,
    WIFI_NAME_VISIBLE,
    WIFI_STOPPED,
    ENGINE_FAILED,
    VPN_NEEDS_CONSENT,
    VPN_FAILED,
    /** 이 앱의 VPN을 열기 전에 다른 앱이 VPN을 켰다. */
    VPN_OTHER_ON,
    VPN_TAKEN_OVER;

    /** WifiManager.LocalOnlyHotspotCallback.onFailed가 주는 번호를 옮긴다. */
    static Problem fromWifiFailure(int reason) {
        return switch (reason) {
            case 1 -> WIFI_NO_CHANNEL;
            case 3 -> WIFI_OTHER_HOTSPOT_ON;
            case 4 -> WIFI_NOT_ALLOWED;
            default -> WIFI_START_FAILED;
        };
    }
}
