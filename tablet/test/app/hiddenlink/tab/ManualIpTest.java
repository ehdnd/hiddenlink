package app.hiddenlink.tab;

import static org.junit.Assert.assertEquals;

import org.junit.Test;

public class ManualIpTest {
    private static ManualIp forTablet(String address, int prefix) {
        return ManualIp.forNetwork(new Net("swlan0", address, prefix));
    }

    @Test
    public void usuallyEndsWith200() {
        assertEquals(new ManualIp("192.168.49.200", "255.255.255.0"),
                forTablet("192.168.49.1", 24));
        assertEquals(new ManualIp("10.34.199.200", "255.255.255.0"),
                forTablet("10.34.199.64", 24));
        assertEquals(new ManualIp("172.20.5.200", "255.255.240.0"),
                forTablet("172.20.5.1", 20));
    }

    @Test
    public void neverRepeatsTheTabletsOwnAddress() {
        assertEquals("192.168.49.199", forTablet("192.168.49.200", 24).address());
        assertEquals("192.168.49.13", forTablet("192.168.49.14", 28).address());
    }

    @Test
    public void staysInsideSmallNetworks() {
        assertEquals(new ManualIp("192.168.49.14", "255.255.255.240"),
                forTablet("192.168.49.1", 28));
        assertEquals("192.168.49.2", forTablet("192.168.49.1", 30).address());
        assertEquals("192.168.49.1", forTablet("192.168.49.2", 30).address());
        // 200이 그 네트워크 자체의 주소라서 쓸 수 없는 경우
        assertEquals("192.168.49.206", forTablet("192.168.49.201", 29).address());
        // 200이 브로드캐스트 주소가 되는 경우는 접두사 30 이하에서는 없다.
        assertEquals("192.168.49.200", forTablet("192.168.49.193", 28).address());
    }
}
