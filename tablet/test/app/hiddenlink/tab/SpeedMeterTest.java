package app.hiddenlink.tab;

import static org.junit.Assert.assertEquals;

import org.junit.Test;

public class SpeedMeterTest {
    @Test
    public void turnsTotalsIntoSpeed() {
        SpeedMeter meter = new SpeedMeter();
        meter.update(1_000, 100, 5_000);
        meter.update(2_000, 350, 25_000);
        assertEquals(new SpeedMeter.Speed(250, 20_000), meter.current(2_100));
    }

    @Test
    public void dropsToZeroWhenTheEngineGoesQuiet() {
        SpeedMeter meter = new SpeedMeter();
        assertEquals(SpeedMeter.Speed.ZERO, meter.current(0));
        meter.update(10_000, 1, 1);
        assertEquals(new SpeedMeter.Speed(1, 1), meter.current(12_499));
        assertEquals(SpeedMeter.Speed.ZERO, meter.current(12_500));
    }

    @Test
    public void showsReadableUnits() {
        assertEquals("0 KB/s", SpeedMeter.format(0));
        assertEquals("1 KB/s", SpeedMeter.format(500));
        assertEquals("12 KB/s", SpeedMeter.format(12_345));
        assertEquals("1.0 MB/s", SpeedMeter.format(1_000_000));
        assertEquals("23.5 MB/s", SpeedMeter.format(23_456_789));
    }
}
