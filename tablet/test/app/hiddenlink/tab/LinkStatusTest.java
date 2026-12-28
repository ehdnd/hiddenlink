package app.hiddenlink.tab;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import app.hiddenlink.tab.LinkStatus.Headline;
import app.hiddenlink.tab.LinkStatus.OtherWifi;
import app.hiddenlink.tab.LinkStatus.Step;
import app.hiddenlink.tab.LinkStatus.Wifi;

import org.junit.Test;

import java.util.List;

public class LinkStatusTest {
    private static final List<Net> NETS = List.of(new Net("swlan0", "192.168.49.1", 24));

    private static LinkStatus found(PhoneState.Kind kind, boolean vpn) {
        return LinkStatus.STOPPED.withWifi(Wifi.HIDDEN).withNets(NETS)
                .withPhone(new PhoneState(kind, "", false)).withVpn(vpn);
    }

    private static void assertShows(LinkStatus status, Headline headline, Step wifi, Step phone,
                                    Step internet) {
        assertEquals(headline, status.headline());
        assertEquals(wifi, status.wifiStep());
        assertEquals(phone, status.phoneStep());
        assertEquals(internet, status.internetStep());
    }

    @Test
    public void stopped() {
        assertShows(LinkStatus.STOPPED, Headline.STOPPED, Step.OFF, Step.OFF, Step.OFF);
        assertShows(LinkStatus.stoppedBy(Problem.VPN_FAILED), Headline.FAILED,
                Step.OFF, Step.OFF, Step.OFF);
        assertFalse(LinkStatus.STOPPED.running());
        assertFalse(LinkStatus.stoppedBy(Problem.VPN_FAILED).running());
    }

    @Test
    public void waitingForTheAccessPoint() {
        LinkStatus starting = LinkStatus.STOPPED.withWifi(Wifi.STARTING);
        assertTrue(starting.running());
        assertShows(starting, Headline.WIFI_STARTING, Step.WORKING, Step.OFF, Step.OFF);
        // 켜졌다는 소식은 왔지만 아직 주소가 없다.
        assertShows(starting.withWifi(Wifi.HIDDEN), Headline.WIFI_STARTING,
                Step.WORKING, Step.OFF, Step.OFF);
        assertShows(starting.withWifi(Wifi.EXTERNAL), Headline.HOTSPOT_OFF,
                Step.NEEDS_USER, Step.OFF, Step.OFF);
    }

    @Test
    public void restartingTheAccessPointHidesOldPhoneState() {
        assertShows(found(PhoneState.Kind.UP, true).withWifi(Wifi.STARTING),
                Headline.WIFI_STARTING, Step.WORKING, Step.OFF, Step.OFF);
    }

    @Test
    public void otherWifiDoesNotChangeTheRest() {
        LinkStatus connected = found(PhoneState.Kind.UP, true);
        LinkStatus warned = connected.withOtherWifi(OtherWifi.CONNECTED);
        assertEquals(OtherWifi.CONNECTED, warned.otherWifi());
        assertShows(warned, Headline.CONNECTED, Step.DONE, Step.DONE, Step.DONE);
        assertEquals(OtherWifi.CONNECTED, warned.withWifi(Wifi.EXTERNAL).withNets(List.of())
                .withPhone(PhoneState.IDLE).withVpn(false).withSpeed(SpeedMeter.Speed.ZERO).otherWifi());
        assertEquals(connected, warned.withOtherWifi(OtherWifi.NONE));
        assertEquals(OtherWifi.NONE, LinkStatus.STOPPED.otherWifi());
        assertShows(LinkStatus.STOPPED.withOtherWifi(OtherWifi.LEFT_ON), Headline.STOPPED,
                Step.OFF, Step.OFF, Step.OFF);
    }

    @Test
    public void anotherReasonForStoppingKeepsTheWifiNotice() {
        LinkStatus ended = LinkStatus.STOPPED.withOtherWifi(OtherWifi.LEFT_ON);
        LinkStatus refused = ended.withProblem(Problem.VPN_NEEDS_CONSENT);
        assertEquals(Headline.FAILED, refused.headline());
        assertEquals(LinkStatus.stoppedBy(Problem.VPN_NEEDS_CONSENT),
                refused.withOtherWifi(OtherWifi.NONE));
        assertEquals(ended, refused.withProblem(null));
    }

    @Test
    public void lookingForThePhone() {
        assertShows(found(PhoneState.Kind.IDLE, false), Headline.SEARCHING,
                Step.DONE, Step.WORKING, Step.OFF);
        assertShows(found(PhoneState.Kind.SEARCHING, false), Headline.SEARCHING,
                Step.DONE, Step.WORKING, Step.OFF);
        assertShows(found(PhoneState.Kind.SEARCHING, true), Headline.LOST,
                Step.DONE, Step.WORKING, Step.OFF);
    }

    @Test
    public void phoneNeedsSomething() {
        for (boolean vpn : new boolean[] {false, true}) {
            assertShows(found(PhoneState.Kind.AUTH_FAILED, vpn), Headline.CODE_NEEDED,
                    Step.DONE, Step.NEEDS_USER, Step.OFF);
            assertShows(found(PhoneState.Kind.CHECKING_CODE, vpn), Headline.CHECKING_CODE,
                    Step.DONE, Step.WORKING, Step.OFF);
            assertShows(found(PhoneState.Kind.NO_INTERNET, vpn), Headline.NO_CELLULAR,
                    Step.DONE, Step.NEEDS_USER, Step.OFF);
        }
    }

    @Test
    public void connected() {
        assertShows(found(PhoneState.Kind.UP, false), Headline.CONNECTING,
                Step.DONE, Step.DONE, Step.WORKING);
        assertShows(found(PhoneState.Kind.UP, true), Headline.CONNECTED,
                Step.DONE, Step.DONE, Step.DONE);
    }

    @Test
    public void phoneIsFoundAsSoonAsItAnswers() {
        for (PhoneState.Kind kind : PhoneState.Kind.values()) {
            boolean answers = kind != PhoneState.Kind.IDLE && kind != PhoneState.Kind.SEARCHING;
            assertEquals(kind.name(), answers, found(kind, false).phoneFound());
        }
        assertFalse(found(PhoneState.Kind.SEARCHING, true).phoneFound());
        assertFalse(LinkStatus.STOPPED.phoneFound());
    }

    @Test
    public void externalHotspotCanDisappear() {
        LinkStatus external = found(PhoneState.Kind.UP, true).withWifi(Wifi.EXTERNAL);
        assertEquals(Headline.CONNECTED, external.headline());
        assertEquals(Headline.HOTSPOT_OFF, external.withNets(List.of()).headline());
    }

    @Test
    public void airDropLinkNeedsNoNetworkOfTheTablet() {
        LinkStatus open = LinkStatus.STOPPED.withWifi(Wifi.AIR_OPEN);
        assertShows(open, Headline.SEARCHING, Step.DONE, Step.WORKING, Step.OFF);
        LinkStatus up = open.withPhone(new PhoneState(PhoneState.Kind.UP, "", true));
        assertShows(up, Headline.CONNECTING, Step.DONE, Step.DONE, Step.WORKING);
        assertShows(up.withVpn(true), Headline.CONNECTED, Step.DONE, Step.DONE, Step.DONE);
    }

    @Test
    public void airDropLinkCanBeClosed() {
        LinkStatus up = found(PhoneState.Kind.UP, true).withNets(List.of());
        assertShows(up.withWifi(Wifi.AIR_WAITING), Headline.AIR_WAITING,
                Step.WORKING, Step.OFF, Step.OFF);
        assertShows(up.withWifi(Wifi.AIR_OFF), Headline.AIR_OFF,
                Step.NEEDS_USER, Step.OFF, Step.OFF);
    }

    @Test
    public void tellsWhenAPhoneThatWasConnectedOverTheAirIsGone() {
        LinkStatus before = LinkStatus.STOPPED.withWifi(Wifi.AIR_OPEN);
        assertFalse("아직 연결된 적이 없다", before.lostOverAir());
        LinkStatus connected = before.withVpn(true)
                .withPhone(new PhoneState(PhoneState.Kind.UP, "", true));
        assertFalse(connected.lostOverAir());
        assertFalse(connected.withPhone(new PhoneState(PhoneState.Kind.NO_INTERNET, "", false))
                .lostOverAir());
        assertTrue(connected.withPhone(PhoneState.IDLE).lostOverAir());
        assertTrue(connected.withWifi(Wifi.AIR_WAITING).lostOverAir());
        assertTrue(connected.withWifi(Wifi.AIR_OFF).lostOverAir());
        assertFalse(LinkStatus.STOPPED.lostOverAir());
        assertFalse("숨김 Wi-Fi", found(PhoneState.Kind.SEARCHING, true).lostOverAir());
    }
}
