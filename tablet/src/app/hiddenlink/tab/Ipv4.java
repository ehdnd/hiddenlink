package app.hiddenlink.tab;

import java.util.regex.Matcher;
import java.util.regex.Pattern;

/** "192.168.49.1" 꼴의 주소를 int로 다룬다. InetAddress는 이름 조회를 할 수 있어 쓰지 않는다. */
final class Ipv4 {
    private static final Pattern DOTTED =
            Pattern.compile("(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3})");

    private Ipv4() {
    }

    static boolean isValid(String text) {
        Matcher m = DOTTED.matcher(text);
        if (!m.matches()) {
            return false;
        }
        for (int i = 1; i <= 4; i++) {
            if (Integer.parseInt(m.group(i)) > 255) {
                return false;
            }
        }
        return true;
    }

    /** {@link #isValid}를 통과한 주소만 받는다. */
    static int parse(String text) {
        int address = 0;
        for (String part : text.split("\\.")) {
            address = address << 8 | Integer.parseInt(part);
        }
        return address;
    }

    static String format(int address) {
        return (address >>> 24) + "." + (address >>> 16 & 0xff) + "."
                + (address >>> 8 & 0xff) + "." + (address & 0xff);
    }

    /** 아이폰의 개인용 핫스팟은 어느 아이폰에서나 172.20.10.0/28을 쓴다. */
    static boolean isIphoneHotspot(String address, int prefix) {
        return prefix == 28 && isValid(address) && (parse(address) & mask(prefix)) == parse("172.20.10.0");
    }

    static int mask(int prefix) {
        return prefix == 0 ? 0 : -1 << (32 - prefix);
    }
}
