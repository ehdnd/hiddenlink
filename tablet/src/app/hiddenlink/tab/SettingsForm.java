package app.hiddenlink.tab;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.EnumSet;
import java.util.List;
import java.util.Set;

/** 설정 화면에 적힌 글자 그대로의 값. 검사를 통과하면 {@link LinkSettings}로 바꾼다. */
record SettingsForm(String ssid, String password, String port, String phoneAddress, String dns) {

    enum Issue { SSID_LENGTH, PASSWORD_LENGTH, PASSWORD_CHARACTERS, PORT, PHONE_ADDRESS, DNS }

    SettingsForm {
        ssid = ssid.trim();
        password = password.trim();
        port = port.trim();
        phoneAddress = phoneAddress.trim();
        dns = dns.trim();
    }

    Set<Issue> issues() {
        Set<Issue> issues = EnumSet.noneOf(Issue.class);
        int ssidBytes = ssid.getBytes(StandardCharsets.UTF_8).length;
        if (ssidBytes < 1 || ssidBytes > 32) {
            issues.add(Issue.SSID_LENGTH);
        }
        if (!password.matches("[ -~]*")) {
            issues.add(Issue.PASSWORD_CHARACTERS);
        } else if (password.length() < 8 || password.length() > 63) {
            issues.add(Issue.PASSWORD_LENGTH);
        }
        if (!port.matches("[0-9]{1,5}") || Integer.parseInt(port) < 1
                || Integer.parseInt(port) > 65535) {
            issues.add(Issue.PORT);
        }
        if (!phoneAddress.isEmpty() && !Ipv4.isValid(phoneAddress)) {
            issues.add(Issue.PHONE_ADDRESS);
        }
        for (String server : dns.split("[,\\s]+")) {
            if (!Ipv4.isValid(server)) {
                issues.add(Issue.DNS);
            }
        }
        return issues;
    }

    /** {@link #issues}가 비어 있을 때만 부른다. */
    LinkSettings toSettings(LinkSettings.WifiMode wifiMode, LinkSettings.Band band, String code) {
        List<String> servers = new ArrayList<>();
        for (String server : dns.split("[,\\s]+")) {
            servers.add(normalize(server));
        }
        String address = phoneAddress.isEmpty() ? "" : normalize(phoneAddress);
        return new LinkSettings(ssid, password, wifiMode, band, Integer.parseInt(port), address,
                servers, code);
    }

    /** "192.168.049.001"처럼 0을 붙여 적은 주소를 표준 표기로 바꾼다. */
    private static String normalize(String address) {
        return Ipv4.format(Ipv4.parse(address));
    }
}
