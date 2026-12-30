package app.hiddenlink.tab;

import static org.junit.Assert.assertEquals;

import org.junit.Test;

import java.util.List;

public class ApInterfaceTest {
    private static final Net HIDDEN = new Net("swlan0", "192.168.49.1", 24);
    private static final Net OTHER = new Net("eth0", "10.0.2.15", 24);

    private final ApInterface wifi = new ApInterface();

    @Test
    public void onlyTheNamedInterfaceCounts() {
        wifi.changed("swlan0");
        assertEquals(List.of(HIDDEN), wifi.own(List.of(OTHER, HIDDEN)));
        assertEquals(List.of(), wifi.own(List.of(OTHER)));
        assertEquals(List.of(HIDDEN), wifi.own(List.of(HIDDEN)));
    }

    @Test
    public void everythingCountsWithoutAName() {
        assertEquals(List.of(OTHER, HIDDEN), wifi.own(List.of(OTHER, HIDDEN)));
        wifi.changed("swlan0");
        wifi.own(List.of(HIDDEN));
        wifi.changed(null);
        assertEquals(List.of(OTHER), wifi.own(List.of(OTHER)));
    }

    @Test
    public void aNameThatNeverHadAnAddressIsNotUsed() {
        wifi.changed("wlan1");
        assertEquals(List.of(OTHER, HIDDEN), wifi.own(List.of(OTHER, HIDDEN)));
        assertEquals(List.of(), wifi.own(List.of()));
        assertEquals(List.of(HIDDEN), wifi.own(List.of(HIDDEN)));
    }

    @Test
    public void theNextWifiMayUseAnotherInterface() {
        wifi.changed("wlan0");
        wifi.own(List.of(new Net("wlan0", "192.168.60.1", 24)));
        wifi.changed(null);
        wifi.changed("swlan0");
        assertEquals(List.of(OTHER), wifi.own(List.of(OTHER)));
        assertEquals(List.of(HIDDEN), wifi.own(List.of(OTHER, HIDDEN)));
        assertEquals(List.of(), wifi.own(List.of(OTHER)));
    }

    @Test
    public void theSameWifiIsKnownAfterARestart() {
        wifi.changed("swlan0");
        wifi.own(List.of(HIDDEN));
        wifi.changed(null);
        wifi.changed("swlan0");
        assertEquals(List.of(), wifi.own(List.of(OTHER)));
    }
}
