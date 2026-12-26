package app.hiddenlink.tab;

import static org.junit.Assert.assertEquals;

import org.junit.Test;

import java.util.List;
import java.util.Set;

public class ApInterfacesTest {
    private static ApInterfaces.Candidate candidate(String name, String address, int prefix) {
        return new ApInterfaces.Candidate(name, true, false, false, address, true, prefix);
    }

    @Test
    public void keepsTheAccessPointAndDropsUpstreamConnections() {
        List<Net> nets = ApInterfaces.select(List.of(
                candidate("wlan0", "192.168.0.12", 24),
                candidate("swlan0", "192.168.49.1", 24),
                candidate("rmnet_data0", "10.64.0.2", 30)), Set.of("wlan0", "rmnet_data0"));
        assertEquals(List.of(new Net("swlan0", "192.168.49.1", 24)), nets);
    }

    @Test
    public void dropsInterfacesThatCannotBeAnAccessPoint() {
        List<Net> nets = ApInterfaces.select(List.of(
                new ApInterfaces.Candidate("ap0", false, false, false, "192.168.49.1", true, 24),
                new ApInterfaces.Candidate("lo", true, true, false, "10.0.0.1", true, 8),
                new ApInterfaces.Candidate("tun0", true, false, true, "172.19.0.1", true, 30),
                new ApInterfaces.Candidate("eth0", true, false, false, "8.8.8.8", false, 24),
                candidate("ap1", "192.168.50.1", 31),
                candidate("ap2", "192.168.51.1", 32)), Set.of());
        assertEquals(List.of(), nets);
    }

    @Test
    public void keepsEveryNetworkTheTabletMade() {
        List<Net> nets = ApInterfaces.select(List.of(
                candidate("ap0", "192.168.49.1", 24),
                candidate("rndis0", "192.168.42.129", 24)), Set.of());
        assertEquals(2, nets.size());
    }
}
