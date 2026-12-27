package app.hiddenlink.tab;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

public class Ipv4Test {
    @Test
    public void acceptsOnlyDottedQuads() {
        assertTrue(Ipv4.isValid("192.168.49.1"));
        assertTrue(Ipv4.isValid("0.0.0.0"));
        assertTrue(Ipv4.isValid("255.255.255.255"));
        for (String bad : new String[] {"", "192.168.49", "192.168.49.256", "192.168.49.1.2",
                "192.168.49.1 ", "192.168..1", "fe80::1", "example.com", "1.1.1.1234", "-1.1.1.1"}) {
            assertFalse(bad, Ipv4.isValid(bad));
        }
    }

    @Test
    public void formatsWhatItParsed() {
        for (String address : new String[] {"0.0.0.0", "10.34.199.64", "192.168.49.1",
                "255.255.255.255"}) {
            assertEquals(address, Ipv4.format(Ipv4.parse(address)));
        }
        assertEquals("192.168.49.1", Ipv4.format(Ipv4.parse("192.168.049.001")));
    }

    @Test
    public void makesSubnetMasks() {
        assertEquals("0.0.0.0", Ipv4.format(Ipv4.mask(0)));
        assertEquals("255.255.240.0", Ipv4.format(Ipv4.mask(20)));
        assertEquals("255.255.255.0", Ipv4.format(Ipv4.mask(24)));
        assertEquals("255.255.255.255", Ipv4.format(Ipv4.mask(32)));
    }

    @Test
    public void onlyThePhonesOwnRangeIsItsHotspot() {
        assertTrue(Ipv4.isIphoneHotspot("172.20.10.2", 28));
        assertTrue(Ipv4.isIphoneHotspot("172.20.10.14", 28));
        assertFalse(Ipv4.isIphoneHotspot("172.20.10.2", 24));
        assertFalse(Ipv4.isIphoneHotspot("172.20.10.18", 28));
        assertFalse(Ipv4.isIphoneHotspot("172.20.11.2", 28));
        assertFalse(Ipv4.isIphoneHotspot("192.168.0.2", 28));
        assertFalse(Ipv4.isIphoneHotspot("fe80::1", 28));
    }
}
