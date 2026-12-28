package app.hiddenlink.tab;

import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;

/**
 * 에어드롭 통로에서 엔진이 기다리는 곳을 알리는 mDNS 꾸러미. 아이폰 앱은 봉주르로 이것을 찾아 접속해 온다. 아이폰 앱도 자기 이름을
 * 알리고 있어서, 통로에 있는지 물어보면 답한다.
 *
 * @param name    이 탭을 가리키는 이름. 기기에 대해 아무것도 말하지 않는 것이어야 한다.
 * @param address 통로에서 탭이 쓰는 IPv6 주소
 */
record Announcement(String name, byte[] address, int port) {
    private static final String SERVICE = "_hiddenlink-tab._tcp.local";
    private static final String PHONE_SERVICE = "_hiddenlink._tcp.local";
    private static final int TTL_SECONDS = 120;

    private static final int PTR = 12;
    private static final int TXT = 16;
    private static final int AAAA = 28;
    private static final int SRV = 33;
    private static final int SHARED = 1; // 같은 이름으로 답하는 기기가 여럿일 수 있다
    private static final int UNIQUE = 0x8001;

    /** 아이폰 앱이 통로에 있는지 묻는다. */
    static byte[] question() {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        writeShorts(out, 0, 0, 1, 0, 0, 0);
        writeBytes(out, encode(PHONE_SERVICE));
        writeShorts(out, PTR, SHARED);
        return out.toByteArray();
    }

    /** 통로에서 받은 꾸러미가 아이폰 앱의 답인가. */
    static boolean isAnswer(byte[] packet, int length) {
        String name = new String(encode(PHONE_SERVICE), StandardCharsets.ISO_8859_1);
        return length > 2 && (packet[2] & 0x80) != 0
                && new String(packet, 0, length, StandardCharsets.ISO_8859_1).contains(name);
    }

    byte[] hello() {
        return packet(TTL_SECONDS);
    }

    /** 이 이름은 이제 없다고 알린다. */
    byte[] goodbye() {
        return packet(0);
    }

    private byte[] packet(int ttl) {
        String instance = name + "." + SERVICE;
        String host = name + ".local";
        ByteArrayOutputStream place = new ByteArrayOutputStream();
        writeShorts(place, 0, 0, port);
        writeBytes(place, encode(host));

        ByteArrayOutputStream out = new ByteArrayOutputStream();
        writeShorts(out, 0, 0x8400, 0, 4, 0, 0); // 묻지 않아도 보내는 답 네 개
        writeRecord(out, SERVICE, PTR, SHARED, ttl, encode(instance));
        writeRecord(out, instance, SRV, UNIQUE, ttl, place.toByteArray());
        writeRecord(out, instance, TXT, UNIQUE, ttl, new byte[1]);
        writeRecord(out, host, AAAA, UNIQUE, ttl, address);
        return out.toByteArray();
    }

    private static void writeRecord(ByteArrayOutputStream out, String name, int type, int kind,
                                    int ttl, byte[] data) {
        writeBytes(out, encode(name));
        writeShorts(out, type, kind, 0, ttl, data.length);
        writeBytes(out, data);
    }

    private static byte[] encode(String name) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        for (String label : name.split("\\.")) {
            byte[] bytes = label.getBytes(StandardCharsets.UTF_8);
            out.write(bytes.length);
            writeBytes(out, bytes);
        }
        out.write(0);
        return out.toByteArray();
    }

    private static void writeShorts(ByteArrayOutputStream out, int... values) {
        for (int value : values) {
            out.write(value >> 8);
            out.write(value);
        }
    }

    private static void writeBytes(ByteArrayOutputStream out, byte[] bytes) {
        out.write(bytes, 0, bytes.length);
    }
}
