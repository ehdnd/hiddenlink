package app.hiddenlink.tab;

import static org.junit.Assert.assertEquals;

import org.junit.Test;

public class ProblemTest {
    /** 번호는 WifiManager.LocalOnlyHotspotCallback의 ERROR_* 상수와 같다. */
    @Test
    public void explainsWhyTheAccessPointFailed() {
        assertEquals(Problem.WIFI_NO_CHANNEL, Problem.fromWifiFailure(1));
        assertEquals(Problem.WIFI_START_FAILED, Problem.fromWifiFailure(2));
        assertEquals(Problem.WIFI_OTHER_HOTSPOT_ON, Problem.fromWifiFailure(3));
        assertEquals(Problem.WIFI_NOT_ALLOWED, Problem.fromWifiFailure(4));
        assertEquals(Problem.WIFI_START_FAILED, Problem.fromWifiFailure(99));
    }
}
