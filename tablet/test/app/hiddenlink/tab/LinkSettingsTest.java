package app.hiddenlink.tab;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotEquals;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

import java.util.List;
import java.util.Random;

public class LinkSettingsTest {
    private static final LinkSettings DEFAULTS =
            LinkSettings.defaults(LinkSettings.WifiMode.BUILT_IN, new Random(1));

    @Test
    public void generatesValidDefaults() {
        Random random = new Random(7);
        for (int i = 0; i < 1_000; i++) {
            LinkSettings settings =
                    LinkSettings.defaults(LinkSettings.WifiMode.BUILT_IN, random);
            assertTrue(settings.ssid(), settings.ssid().matches("hl-[1-9][0-9]{3}"));
            assertTrue(settings.password(), settings.password().matches("[a-hjkmnp-z2-9]{12}"));
        }
        assertEquals(7890, DEFAULTS.port());
        assertEquals(List.of("1.1.1.1", "8.8.8.8"), DEFAULTS.dns());
        assertEquals("", DEFAULTS.code());
        assertEquals("", DEFAULTS.phoneAddress());
        assertNotEquals(DEFAULTS.password(),
                LinkSettings.defaults(LinkSettings.WifiMode.BUILT_IN, random).password());
    }

    @Test
    public void unknownWifiModeFallsBack() {
        for (LinkSettings.WifiMode mode : LinkSettings.WifiMode.values()) {
            for (LinkSettings.WifiMode fallback : LinkSettings.WifiMode.values()) {
                assertEquals(mode, LinkSettings.WifiMode.named(mode.name(), fallback));
                assertEquals(fallback, LinkSettings.WifiMode.named("AIRDROP", fallback));
                assertEquals(fallback, LinkSettings.WifiMode.named("", fallback));
            }
        }
    }

    @Test
    public void onlyWifiSettingsNeedANewAccessPoint() {
        assertTrue(DEFAULTS.usesSameWifi(DEFAULTS.withCode("123456")));
        assertFalse(DEFAULTS.usesSameWifi(new LinkSettings("other", DEFAULTS.password(),
                DEFAULTS.wifiMode(), DEFAULTS.band(), 7890, "", DEFAULTS.dns(), "")));
        assertFalse(DEFAULTS.usesSameWifi(new LinkSettings(DEFAULTS.ssid(), "other password",
                DEFAULTS.wifiMode(), DEFAULTS.band(), 7890, "", DEFAULTS.dns(), "")));
        assertFalse(DEFAULTS.usesSameWifi(new LinkSettings(DEFAULTS.ssid(), DEFAULTS.password(),
                LinkSettings.WifiMode.EXTERNAL, DEFAULTS.band(), 7890, "", DEFAULTS.dns(), "")));
        assertFalse(DEFAULTS.usesSameWifi(new LinkSettings(DEFAULTS.ssid(), DEFAULTS.password(),
                DEFAULTS.wifiMode(), LinkSettings.Band.GHZ_2, 7890, "", DEFAULTS.dns(), "")));
    }

    @Test
    public void nameAndPasswordDoNotMatterForAnotherHotspot() {
        LinkSettings external =
                LinkSettings.defaults(LinkSettings.WifiMode.EXTERNAL, new Random(1));
        assertTrue(external.usesSameWifi(new LinkSettings("other", "other password",
                LinkSettings.WifiMode.EXTERNAL, LinkSettings.Band.GHZ_2, 7890, "",
                external.dns(), "")));
    }
}
