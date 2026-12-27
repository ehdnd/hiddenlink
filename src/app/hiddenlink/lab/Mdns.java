package app.hiddenlink.lab;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.nio.BufferUnderflowException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;

/** 멀티캐스트 DNS(봉주르) 꾸러미를 만들고 읽는다. 이 시험에 필요한 만큼만 안다. */
final class Mdns {
    static final int PORT = 5353;
    static final byte[] GROUP = {(byte) 0xff, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, (byte) 0xfb};
    /** 아이폰 앱이 자기를 알리는 이름과 에어드롭이 쓰는 이름. */
    static final String PHONE = "_hiddenlink._tcp.local";
    static final String AIRDROP = "_airdrop._tcp.local";
    /** 탭이 자기를 알리는 이름. 아이폰 앱이 이것을 찾아 들어온다. */
    static final String TABLET_TCP = "_hiddenlink-tab._tcp.local";
    static final String TABLET_UDP = "_hiddenlink-tab._udp.local";

    private static final int PTR = 12;
    private static final int TXT = 16;
    private static final int AAAA = 28;
    private static final int SRV = 33;

    /** 답에 들어 있던 한 줄. target은 PTR과 SRV에만, port는 SRV에만 있다. */
    record Entry(String name, int type, String target, int port) {
        boolean isPointer() {
            return type == PTR;
        }
    }

    private Mdns() {
    }

    /** @param direct 여럿에게 알리지 말고 물은 쪽에만 답해 달라고 한다. */
    static byte[] question(boolean direct, String... names) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        shorts(out, 0, 0, names.length, 0, 0, 0);
        for (String name : names) {
            name(out, name);
            shorts(out, PTR, direct ? 0x8001 : 1);
        }
        return out.toByteArray();
    }

    /** @param id 이름 뒤에 붙일 것. 이것이 다르면 아이폰은 새로 나타난 탭으로 안다. */
    static byte[] announcement(String id, byte[] address, int port, String... services) {
        String host = "hiddenlink-tab" + id + ".local";
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        shorts(out, 0, 0x8400, 0, 3 * services.length + 1, 0, 0);
        for (String service : services) {
            String instance = "tab" + id + "." + service;
            ByteArrayOutputStream pointer = new ByteArrayOutputStream();
            name(pointer, instance);
            record(out, service, PTR, false, pointer);
            ByteArrayOutputStream place = new ByteArrayOutputStream();
            shorts(place, 0, 0, port);
            name(place, host);
            record(out, instance, SRV, true, place);
            ByteArrayOutputStream nothing = new ByteArrayOutputStream();
            nothing.write(0);
            record(out, instance, TXT, true, nothing);
        }
        ByteArrayOutputStream place = new ByteArrayOutputStream();
        place.writeBytes(address);
        record(out, host, AAAA, true, place);
        return out.toByteArray();
    }

    /** 답이 아니면 빈 목록을 준다. */
    static List<Entry> read(byte[] data, int length) throws IOException {
        List<Entry> entries = new ArrayList<>();
        ByteBuffer in = ByteBuffer.wrap(data, 0, length);
        try {
            in.getShort();
            if ((in.getShort() & 0x8000) == 0) {
                return entries;
            }
            int questions = in.getShort() & 0xffff;
            int records = (in.getShort() & 0xffff) + (in.getShort() & 0xffff) + (in.getShort() & 0xffff);
            for (int i = 0; i < questions; i++) {
                name(in);
                in.getInt();
            }
            for (int i = 0; i < records; i++) {
                String name = name(in);
                int type = in.getShort() & 0xffff;
                in.getShort();
                in.getInt();
                int end = (in.getShort() & 0xffff) + in.position();
                if (type == PTR) {
                    entries.add(new Entry(name, type, name(in), 0));
                } else if (type == SRV) {
                    in.getInt();
                    int port = in.getShort() & 0xffff;
                    entries.add(new Entry(name, type, name(in), port));
                }
                in.position(end);
            }
        } catch (BufferUnderflowException | IllegalArgumentException e) {
            throw new IOException("깨진 답", e);
        }
        return entries;
    }

    private static void record(ByteArrayOutputStream out, String name, int type, boolean only, ByteArrayOutputStream data) {
        name(out, name);
        shorts(out, type, only ? 0x8001 : 1, 0, 120, data.size());
        out.writeBytes(data.toByteArray());
    }

    private static void name(ByteArrayOutputStream out, String name) {
        for (String label : name.split("\\.")) {
            byte[] bytes = label.getBytes(StandardCharsets.UTF_8);
            out.write(bytes.length);
            out.writeBytes(bytes);
        }
        out.write(0);
    }

    private static String name(ByteBuffer in) throws IOException {
        StringBuilder name = new StringBuilder();
        int back = -1;
        for (int steps = 0; steps < 128; steps++) {
            int size = in.get() & 0xff;
            if (size == 0) {
                if (back >= 0) {
                    in.position(back);
                }
                return name.toString();
            }
            if (size >= 0xc0) {
                int place = (size & 0x3f) << 8 | in.get() & 0xff;
                back = back < 0 ? in.position() : back;
                in.position(place);
                continue;
            }
            byte[] label = new byte[size];
            in.get(label);
            name.append(name.length() == 0 ? "" : ".").append(new String(label, StandardCharsets.UTF_8));
        }
        throw new IOException("끝나지 않는 이름");
    }

    private static void shorts(ByteArrayOutputStream out, int... values) {
        for (int value : values) {
            out.write(value >> 8);
            out.write(value);
        }
    }
}
