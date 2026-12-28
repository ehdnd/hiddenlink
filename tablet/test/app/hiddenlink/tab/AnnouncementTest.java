package app.hiddenlink.tab;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.List;

public class AnnouncementTest {
    private static final byte[] ADDRESS =
            {(byte) 0xfe, (byte) 0x80, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8};
    private static final Announcement TAB = new Announcement("tab12ab", ADDRESS, 40_123);

    private record Answer(String name, int type, int kind, int ttl, String data) {
    }

    private static List<Answer> read(byte[] packet) {
        ByteBuffer in = ByteBuffer.wrap(packet);
        assertEquals("번호", 0, in.getShort());
        assertEquals("묻지 않은 답", (short) 0x8400, in.getShort());
        assertEquals("질문", 0, in.getShort());
        int count = in.getShort();
        assertEquals(0, in.getInt());
        List<Answer> answers = new ArrayList<>();
        for (int i = 0; i < count; i++) {
            String name = readName(in);
            int type = in.getShort();
            int kind = in.getShort() & 0xffff;
            int ttl = in.getInt();
            int end = in.getShort() + in.position();
            String data = switch (type) {
                case 12 -> readName(in);
                case 33 -> in.getShort() + " " + in.getShort() + " " + (in.getShort() & 0xffff)
                        + " " + readName(in);
                default -> readHex(in, end);
            };
            assertEquals("적힌 길이", end, in.position());
            answers.add(new Answer(name, type, kind, ttl, data));
        }
        assertFalse(in.hasRemaining());
        return answers;
    }

    private static String readName(ByteBuffer in) {
        StringBuilder name = new StringBuilder();
        for (int length = in.get(); length > 0; length = in.get()) {
            for (int i = 0; i < length; i++) {
                name.append((char) in.get());
            }
            name.append('.');
        }
        return name.toString();
    }

    private static String readHex(ByteBuffer in, int end) {
        StringBuilder hex = new StringBuilder();
        while (in.position() < end) {
            hex.append(String.format("%02x", in.get()));
        }
        return hex.toString();
    }

    private static List<Answer> answers(int ttl) {
        String service = "_hiddenlink-tab._tcp.local.";
        String instance = "tab12ab." + service;
        return List.of(new Answer(service, 12, 1, ttl, instance),
                new Answer(instance, 33, 0x8001, ttl, "0 0 40123 tab12ab.local."),
                new Answer(instance, 16, 0x8001, ttl, "00"),
                new Answer("tab12ab.local.", 28, 0x8001, ttl, "fe800000000000000102030405060708"));
    }

    @Test
    public void saysWhereTheEngineWaits() {
        assertEquals(answers(120), read(TAB.hello()));
    }

    @Test
    public void asksForThePhone() {
        ByteBuffer in = ByteBuffer.wrap(Announcement.question());
        assertEquals("질문 하나", 1L << 16, in.getLong());
        assertEquals("답은 없음", 0, in.getInt());
        assertEquals("_hiddenlink._tcp.local.", readName(in));
        assertEquals("PTR, 모두에게 답할 것", 12 << 16 | 1, in.getInt());
        assertFalse(in.hasRemaining());
    }

    @Test
    public void knowsThePhoneByItsAnswer() {
        byte[] answer = Announcement.question();
        assertFalse("탭이 물은 것", Announcement.isAnswer(answer, answer.length));
        answer[2] = (byte) 0x84;
        assertTrue(Announcement.isAnswer(answer, answer.length));
        assertFalse("잘린 것", Announcement.isAnswer(answer, 20));
        assertFalse("빈 것", Announcement.isAnswer(new byte[0], 0));
        assertFalse("탭이 알린 것", Announcement.isAnswer(TAB.hello(), TAB.hello().length));
    }

    @Test
    public void takesTheNameBack() {
        assertEquals(answers(0), read(TAB.goodbye()));
    }
}
