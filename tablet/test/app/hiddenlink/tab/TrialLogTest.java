package app.hiddenlink.tab;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import org.junit.Before;
import org.junit.Rule;
import org.junit.Test;
import org.junit.rules.TemporaryFolder;

import java.nio.charset.StandardCharsets;

public class TrialLogTest {
    @Rule
    public final TemporaryFolder folder = new TemporaryFolder();
    private TrialLog log;

    @Before
    public void open() {
        log = new TrialLog(folder.getRoot().toPath());
    }

    @Test
    public void keepsLinesWithTheirTime() {
        assertEquals("", log.read());
        log.add("통로가 생김");
        new TrialLog(folder.getRoot().toPath()).add("통로가 사라짐"); // 앱이 다시 실행된 것
        assertTrue(log.read(), log.read().matches("\\d\\d:\\d\\d:\\d\\d\\.\\d 통로가 생김\\n"
                + "\\d\\d:\\d\\d:\\d\\d\\.\\d 통로가 사라짐\\n"));
    }

    @Test
    public void forgetsTheOldestWhenItGrowsTooLong() {
        String text = "가나다라마바사아자차".repeat(20);
        int lines = 0;
        while (log.read().contains(" 0 ") || lines == 0) {
            log.add(lines++ + " " + text);
            assertTrue(size() <= TrialLog.LIMIT_BYTES);
        }
        assertTrue("반만 버린다: " + size(), size() > TrialLog.LIMIT_BYTES / 2 - 1_000);
        String[] left = log.read().split("\n");
        for (int i = 0; i < left.length; i++) { // 줄이 중간에 잘리거나 빠지지 않는다.
            assertTrue(left[i], left[i].matches("\\S+ " + (lines - left.length + i) + " " + text));
        }
    }

    private int size() {
        return log.read().getBytes(StandardCharsets.UTF_8).length;
    }

    @Test
    public void leavesOutAddresses() {
        String hidden = TrialLog.withoutAddresses("read tcp [fe80::a1b:2cff:fe3d:4e5f%mosey0]:7891->"
                + "[fe80::1%mosey0]:50123: connection reset; 192.168.49.1:7890 or 02:00:5e:10:00:01");
        assertEquals("read tcp [(주소)]:7891->[(주소)]:50123: connection reset; (주소):7890 or (주소)",
                hidden);
        String counted = "connections from the phone: 24 spare, 3 new, 2 used, longest wait 12 ms";
        assertEquals(counted, TrialLog.withoutAddresses(counted));
        assertFalse(TrialLog.withoutAddresses("::1").contains("1"));
    }
}
