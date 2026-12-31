package app.hiddenlink.tab;

import static org.junit.Assert.assertEquals;

import app.hiddenlink.tab.TrafficMeter.Traffic;

import org.junit.Test;

public class TrafficMeterTest {
    private final TrafficMeter meter = new TrafficMeter();

    @Test
    public void turnsCountsIntoSpeed() {
        meter.update(1_000, 100, 5_000);
        meter.update(2_000, 350, 25_000);
        assertEquals(new Traffic(250, 20_000, 25_350), meter.current(2_100));
    }

    @Test
    public void onlyTheTotalStaysWhenTheEngineGoesQuiet() {
        assertEquals(Traffic.NONE, meter.current(0));
        meter.update(10_000, 1, 1);
        assertEquals(new Traffic(1, 1, 2), meter.current(12_499));
        assertEquals(new Traffic(0, 0, 2), meter.current(12_500));
    }

    @Test
    public void goesOnCountingWithANewEngine() {
        meter.update(1_000, 100, 5_000);
        meter.restart();
        assertEquals(new Traffic(0, 0, 5_100), meter.current(1_100));
        meter.update(2_000, 10, 70);
        assertEquals(new Traffic(10, 70, 5_180), meter.current(2_000));
    }

    @Test
    public void showsReadableUnits() {
        assertEquals("0 KB", TrafficMeter.format(0));
        assertEquals("1 KB", TrafficMeter.format(500));
        assertEquals("12 KB", TrafficMeter.format(12_345));
        assertEquals("1.0 MB", TrafficMeter.format(1_000_000));
        assertEquals("23.5 MB", TrafficMeter.format(23_456_789));
        assertEquals("1.23 GB", TrafficMeter.format(1_234_567_890));
    }
}
