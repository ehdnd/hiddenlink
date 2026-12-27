package app.hiddenlink.tab;

/** 아이폰 카메라가 읽는 Wi-Fi QR 코드의 내용. */
final class WifiQr {
    private WifiQr() {
    }

    static String hiddenNetwork(String ssid, String password) {
        return "WIFI:T:WPA;S:" + escape(ssid) + ";P:" + escape(password) + ";H:true;;";
    }

    private static String escape(String text) {
        return text.replaceAll("([\\\\;,:\"])", "\\\\$1");
    }
}
