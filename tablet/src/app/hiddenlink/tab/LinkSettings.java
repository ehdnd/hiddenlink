package app.hiddenlink.tab;

import java.util.List;
import java.util.Random;

/**
 * 저장해 두는 설정.
 *
 * @param phoneAddress 아이폰의 고정 주소. 비어 있으면 자동으로 찾는다.
 * @param code         아이폰 화면에 나오는 6자리 연결 코드. 비어 있으면 아직 입력하지 않은 것이다.
 */
record LinkSettings(String ssid, String password, WifiMode wifiMode, Band band, int port,
                    String phoneAddress, List<String> dns, String code) {

    /** 아이폰과 무엇으로 잇는가. */
    enum WifiMode {
        /** 이 앱이 숨김 Wi-Fi를 만든다. */
        BUILT_IN,
        /** 탭 설정이나 다른 앱에서 켜 둔 숨김 핫스팟을 쓴다. */
        EXTERNAL,
        /** Wi-Fi를 만들지 않고, 에어드롭이 두 기기 사이에 여는 통로를 쓴다. */
        AIRDROP
    }

    enum Band { AUTO, GHZ_5, GHZ_2 }

    static final int DEFAULT_PORT = 7890;
    static final List<String> DEFAULT_DNS = List.of("1.1.1.1", "8.8.8.8");

    private static final int PASSWORD_LENGTH = 12;
    /** 서로 헷갈리는 글자(0 o, 1 l i)를 뺐다. */
    private static final String PASSWORD_CHARACTERS = "abcdefghjkmnpqrstuvwxyz23456789";

    static LinkSettings defaults(WifiMode wifiMode, Random random) {
        String ssid = "hl-" + (1000 + random.nextInt(9000));
        StringBuilder password = new StringBuilder();
        for (int i = 0; i < PASSWORD_LENGTH; i++) {
            password.append(PASSWORD_CHARACTERS.charAt(random.nextInt(PASSWORD_CHARACTERS.length())));
        }
        return new LinkSettings(ssid, password.toString(), wifiMode, Band.AUTO, DEFAULT_PORT, "",
                DEFAULT_DNS, "");
    }

    LinkSettings withCode(String newCode) {
        return new LinkSettings(ssid, password, wifiMode, band, port, phoneAddress, dns, newCode);
    }

    /** 이 설정으로 켜 둔 Wi-Fi를 다시 켜지 않고 {@code other}로 바꿀 수 있는가. */
    boolean usesSameWifi(LinkSettings other) {
        return wifiMode == other.wifiMode && (wifiMode != WifiMode.BUILT_IN
                || ssid.equals(other.ssid) && password.equals(other.password)
                && band == other.band);
    }
}
