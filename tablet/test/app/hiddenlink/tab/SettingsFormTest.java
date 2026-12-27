package app.hiddenlink.tab;

import static org.junit.Assert.assertEquals;

import app.hiddenlink.tab.SettingsForm.Issue;

import org.junit.Test;

import java.util.List;
import java.util.Set;

public class SettingsFormTest {
    private static SettingsForm form(String ssid, String password, String port, String address,
                                     String dns) {
        return new SettingsForm(ssid, password, port, address, dns);
    }

    private static Set<Issue> ssid(String ssid) {
        return form(ssid, "password", "7890", "", "1.1.1.1").issues();
    }

    private static Set<Issue> password(String password) {
        return form("hl-1234", password, "7890", "", "1.1.1.1").issues();
    }

    private static Set<Issue> port(String port) {
        return form("hl-1234", "password", port, "", "1.1.1.1").issues();
    }

    private static Set<Issue> address(String address) {
        return form("hl-1234", "password", "7890", address, "1.1.1.1").issues();
    }

    private static Set<Issue> dns(String dns) {
        return form("hl-1234", "password", "7890", "", dns).issues();
    }

    @Test
    public void networkNameIsLimitedInBytes() {
        assertEquals(Set.of(), ssid("a"));
        assertEquals(Set.of(), ssid("a".repeat(32)));
        assertEquals(Set.of(), ssid("가".repeat(10)));
        assertEquals(Set.of(Issue.SSID_LENGTH), ssid(""));
        assertEquals(Set.of(Issue.SSID_LENGTH), ssid("   "));
        assertEquals(Set.of(Issue.SSID_LENGTH), ssid("a".repeat(33)));
        assertEquals(Set.of(Issue.SSID_LENGTH), ssid("가".repeat(11)));
    }

    @Test
    public void passwordFollowsWpa2Rules() {
        assertEquals(Set.of(), password("12345678"));
        assertEquals(Set.of(), password("p@ss word;\"\\~"));
        assertEquals(Set.of(), password("a".repeat(63)));
        assertEquals(Set.of(Issue.PASSWORD_LENGTH), password("1234567"));
        assertEquals(Set.of(Issue.PASSWORD_LENGTH), password("a".repeat(64)));
        assertEquals(Set.of(Issue.PASSWORD_CHARACTERS), password("비밀번호열여섯자리"));
        assertEquals(Set.of(Issue.PASSWORD_CHARACTERS), password("pass\tword"));
    }

    @Test
    public void portIsBetween1And65535() {
        assertEquals(Set.of(), port("1"));
        assertEquals(Set.of(), port("65535"));
        for (String bad : new String[] {"", "0", "65536", "99999", "123456", "-1", "78 90", "abc"}) {
            assertEquals(bad, Set.of(Issue.PORT), port(bad));
        }
    }

    @Test
    public void phoneAddressIsOptional() {
        assertEquals(Set.of(), address(""));
        assertEquals(Set.of(), address(" 192.168.49.50 "));
        assertEquals(Set.of(Issue.PHONE_ADDRESS), address("192.168.49"));
        assertEquals(Set.of(Issue.PHONE_ADDRESS), address("192.168.49.50:7890"));
    }

    @Test
    public void dnsListNeedsAtLeastOneAddress() {
        assertEquals(Set.of(), dns("1.1.1.1"));
        assertEquals(Set.of(), dns("1.1.1.1, 8.8.8.8 9.9.9.9"));
        assertEquals(Set.of(Issue.DNS), dns(""));
        assertEquals(Set.of(Issue.DNS), dns("dns.google"));
        assertEquals(Set.of(Issue.DNS), dns(",1.1.1.1"));
    }

    @Test
    public void reportsEveryProblemAtOnce() {
        assertEquals(Set.of(Issue.SSID_LENGTH, Issue.PASSWORD_LENGTH, Issue.PORT,
                        Issue.PHONE_ADDRESS, Issue.DNS),
                form("", "short", "0", "x", "x").issues());
    }

    @Test
    public void turnsIntoSettings() {
        LinkSettings settings = form(" 내 탭 ", "password", " 8080 ", "192.168.049.050",
                "9.9.9.9,  1.1.1.1").toSettings(LinkSettings.WifiMode.EXTERNAL,
                LinkSettings.Band.GHZ_2, "123456");
        assertEquals(new LinkSettings("내 탭", "password", LinkSettings.WifiMode.EXTERNAL,
                LinkSettings.Band.GHZ_2, 8080, "192.168.49.50", List.of("9.9.9.9", "1.1.1.1"),
                "123456"), settings);
    }
}
