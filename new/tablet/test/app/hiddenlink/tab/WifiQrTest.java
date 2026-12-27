package app.hiddenlink.tab;

import static org.junit.Assert.assertEquals;

import org.junit.Test;

public class WifiQrTest {
    @Test
    public void marksTheNetworkAsHidden() {
        assertEquals("WIFI:T:WPA;S:hl-1234;P:abcdefgh2345;H:true;;",
                WifiQr.hiddenNetwork("hl-1234", "abcdefgh2345"));
    }

    @Test
    public void escapesSeparators() {
        assertEquals("WIFI:T:WPA;S:a\\;b\\,c;P:d\\:e\\\"f\\\\g;H:true;;",
                WifiQr.hiddenNetwork("a;b,c", "d:e\"f\\g"));
    }

    @Test
    public void leavesOtherCharactersAlone() {
        assertEquals("WIFI:T:WPA;S:내 탭$1;P:a b.c-d_e;H:true;;",
                WifiQr.hiddenNetwork("내 탭$1", "a b.c-d_e"));
    }
}
