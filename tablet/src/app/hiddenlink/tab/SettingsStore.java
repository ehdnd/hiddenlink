package app.hiddenlink.tab;

import android.content.Context;
import android.content.SharedPreferences;
import android.os.Build;

import java.security.SecureRandom;
import java.util.List;

/** 설정을 이 앱만 읽을 수 있는 곳에 저장한다. */
final class SettingsStore {
    private static final String SSID = "ssid";
    private static final String PASSWORD = "password";
    private static final String WIFI_MODE = "wifi_mode";
    private static final String BAND = "band";
    private static final String PORT = "port";
    private static final String PHONE_ADDRESS = "phone_address";
    private static final String DNS = "dns";
    private static final String CODE = "code";
    private static final String AIR_KEY = "air_key";
    private static final String AIR_CODE = "air_code";

    private final SharedPreferences prefs;

    SettingsStore(Context context) {
        prefs = context.getSharedPreferences("settings", Context.MODE_PRIVATE);
        if (!prefs.contains(SSID)) {
            save(LinkSettings.defaults(canCreateHiddenWifi()
                    ? LinkSettings.WifiMode.BUILT_IN : LinkSettings.WifiMode.EXTERNAL,
                    new SecureRandom()));
        }
    }

    /** 앱이 숨김 Wi-Fi를 직접 만드는 기능은 Android 13부터 있다. */
    static boolean canCreateHiddenWifi() {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU;
    }

    LinkSettings load() {
        return new LinkSettings(
                prefs.getString(SSID, ""),
                prefs.getString(PASSWORD, ""),
                LinkSettings.WifiMode.valueOf(prefs.getString(WIFI_MODE, "")),
                LinkSettings.Band.valueOf(prefs.getString(BAND, "")),
                prefs.getInt(PORT, 0),
                prefs.getString(PHONE_ADDRESS, ""),
                List.of(prefs.getString(DNS, "").split(",")),
                prefs.getString(CODE, ""));
    }

    /** 에어드롭 통로로 아이폰과 짝을 지을 때 쓰는 것. 처음 필요할 때 만든다. 다른 방식으로 이으면 null이다. */
    AirPairing airPairing() {
        if (load().wifiMode() != LinkSettings.WifiMode.AIRDROP) {
            return null;
        }
        if (!prefs.contains(AIR_KEY)) {
            renewAirPairing();
        }
        return new AirPairing(prefs.getString(AIR_KEY, ""), prefs.getString(AIR_CODE, ""));
    }

    /** 새로 만든다. 지금까지 짝을 지은 아이폰은 더 들어오지 못한다. */
    void renewAirPairing() {
        AirPairing pairing = AirPairing.create();
        prefs.edit()
                .putString(AIR_KEY, pairing.key())
                .putString(AIR_CODE, pairing.code())
                .apply();
    }

    void save(LinkSettings settings) {
        prefs.edit()
                .putString(SSID, settings.ssid())
                .putString(PASSWORD, settings.password())
                .putString(WIFI_MODE, settings.wifiMode().name())
                .putString(BAND, settings.band().name())
                .putInt(PORT, settings.port())
                .putString(PHONE_ADDRESS, settings.phoneAddress())
                .putString(DNS, String.join(",", settings.dns()))
                .putString(CODE, settings.code())
                .apply();
    }
}
