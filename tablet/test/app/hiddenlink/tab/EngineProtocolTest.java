package app.hiddenlink.tab;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import app.hiddenlink.tab.EngineProtocol.Event;

import org.json.JSONException;
import org.json.JSONObject;
import org.junit.Test;

import java.util.List;

public class EngineProtocolTest {
    private static LinkSettings settings(String phoneAddress, String code) {
        return new LinkSettings("hl-1234", "password", LinkSettings.WifiMode.BUILT_IN,
                LinkSettings.Band.AUTO, 7890, phoneAddress, List.of("1.1.1.1", "8.8.8.8"), code);
    }

    private static void assertSameJson(String expected, String actual) throws JSONException {
        assertTrue(actual, new JSONObject(expected).similar(new JSONObject(actual)));
        assertFalse("한 메시지는 한 줄이어야 한다", actual.contains("\n"));
    }

    @Test
    public void encodesConfig() throws JSONException {
        assertSameJson("{\"t\":\"config\",\"port\":7890,\"user\":\"tab\",\"pass\":\"012345\","
                        + "\"dns\":[\"1.1.1.1\",\"8.8.8.8\"],\"dns_ip\":\"172.19.0.2\",\"addr\":\"\"}",
                EngineProtocol.config(settings("", "012345")));
    }

    @Test
    public void addsThePortToAFixedAddress() throws JSONException {
        JSONObject config =
                new JSONObject(EngineProtocol.config(settings("192.168.49.50", "")));
        assertEquals("192.168.49.50:7890", config.getString("addr"));
        assertEquals("", config.getString("pass"));
    }

    @Test
    public void neverDialsThePhoneOverTheAirDropLink() throws JSONException {
        LinkSettings settings = new LinkSettings("hl-1234", "password",
                LinkSettings.WifiMode.AIRDROP, LinkSettings.Band.AUTO, 7890, "192.168.49.50",
                List.of("1.1.1.1"), "012345");
        assertSameJson("{\"t\":\"config\",\"port\":7890,\"user\":\"tab\",\"pass\":\"012345\","
                        + "\"dns\":[\"1.1.1.1\"],\"dns_ip\":\"172.19.0.2\",\"addr\":\"\"}",
                EngineProtocol.config(settings));
    }

    @Test
    public void asksToWaitForThePairedPhone() throws JSONException {
        AirPairing pairing = AirPairing.create();
        JSONObject listen = new JSONObject(EngineProtocol.listen(7891, pairing));
        assertSameJson("{\"t\":\"listen\",\"port\":7891,\"key\":\"" + pairing.key()
                + "\",\"secret\":\"" + pairing.secret() + "\"}", listen.toString());
        assertEquals(new Event.Listening(40_123),
                EngineProtocol.parse("{\"t\":\"listening\",\"port\":40123}"));
    }

    @Test
    public void encodesNetworks() throws JSONException {
        assertSameJson("{\"t\":\"nets\",\"nets\":[{\"name\":\"swlan0\",\"addr\":\"192.168.49.1\","
                        + "\"prefix\":24}]}",
                EngineProtocol.nets(List.of(new Net("swlan0", "192.168.49.1", 24))));
        assertSameJson("{\"t\":\"nets\",\"nets\":[]}", EngineProtocol.nets(List.of()));
    }

    @Test
    public void encodesCommands() throws JSONException {
        assertSameJson("{\"t\":\"tun\",\"mtu\":8500}", EngineProtocol.tun(8500));
        assertSameJson("{\"t\":\"quit\"}", EngineProtocol.quit());
    }

    @Test
    public void readsEveryState() throws JSONException {
        for (String[] state : new String[][] {{"idle", "IDLE"}, {"searching", "SEARCHING"},
                {"auth_failed", "AUTH_FAILED"}, {"no_internet", "NO_INTERNET"}, {"up", "UP"}}) {
            Event event = EngineProtocol.parse("{\"t\":\"state\",\"state\":\"" + state[0]
                    + "\",\"addr\":\"\",\"udp\":\"none\",\"rtt_ms\":0,\"msg\":\"\"}");
            assertEquals(new Event.State(new PhoneState(PhoneState.Kind.valueOf(state[1]), "",
                    false), ""), event);
        }
    }

    @Test
    public void readsAddressAndUdpSupport() throws JSONException {
        PhoneState withUdp = new PhoneState(PhoneState.Kind.UP, "192.168.49.50", true);
        assertEquals(new Event.State(withUdp, ""),
                EngineProtocol.parse("{\"t\":\"state\",\"state\":\"up\","
                        + "\"addr\":\"192.168.49.50:7890\",\"udp\":\"uot\",\"rtt_ms\":42}"));
        assertEquals(new Event.State(withUdp, ""),
                EngineProtocol.parse("{\"t\":\"state\",\"state\":\"up\","
                        + "\"addr\":\"192.168.49.50\",\"udp\":\"assoc\"}"));
    }

    @Test
    public void readsTheHintWhyTheStateIsBad() throws JSONException {
        PhoneState searching = new PhoneState(PhoneState.Kind.SEARCHING, "", false);
        assertEquals(new Event.State(searching, "nothing listens on port 7890"),
                EngineProtocol.parse("{\"t\":\"state\",\"state\":\"searching\",\"udp\":\"none\","
                        + "\"msg\":\"nothing listens on port 7890\"}"));
    }

    @Test
    public void readsOtherMessages() throws JSONException {
        assertEquals(new Event.Hello(), EngineProtocol.parse("{\"t\":\"hello\",\"version\":\"1\"}"));
        assertEquals(new Event.Stats(3_000_000_000L, 5_000_000_000L), EngineProtocol.parse(
                "{\"t\":\"stats\",\"up\":3000000000,\"down\":5000000000,\"tcp\":2,\"udp\":1}"));
        assertEquals(new Event.Log("warn", "안녕"),
                EngineProtocol.parse("{\"t\":\"log\",\"lvl\":\"warn\",\"msg\":\"안녕\"}"));
    }

    @Test
    public void ignoresWhatItDoesNotKnow() throws JSONException {
        assertEquals(new Event.Unknown(), EngineProtocol.parse("{\"t\":\"something_new\"}"));
        assertEquals(new Event.Unknown(), EngineProtocol.parse("{}"));
        assertEquals(new Event.Unknown(),
                EngineProtocol.parse("{\"t\":\"state\",\"state\":\"something_new\"}"));
    }

    @Test(expected = JSONException.class)
    public void rejectsBrokenLines() throws JSONException {
        EngineProtocol.parse("{\"t\":\"state\"");
    }
}
