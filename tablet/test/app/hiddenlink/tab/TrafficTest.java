package app.hiddenlink.tab;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

public class TrafficTest {
    @Test
    public void addsUpAndRemembersTheBestSecond() {
        Traffic traffic = new Traffic();
        assertTrue(traffic.isEmpty());
        traffic.add(new SpeedMeter.Speed(200_000, 4_000_000));
        traffic.add(new SpeedMeter.Speed(1_500_000, 0));
        traffic.add(new SpeedMeter.Speed(0, 2_500_000));
        assertFalse(traffic.isEmpty());
        assertEquals("받음 6.5 MB(가장 빠를 때 4.0 MB/s), 보냄 1.7 MB(가장 빠를 때 1.5 MB/s)",
                traffic.toString());
    }
}
