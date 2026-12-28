package app.hiddenlink.tab;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.util.List;

/** 엔진과 주고받는 한 줄짜리 JSON 메시지. */
final class EngineProtocol {
    /** VPN 안에서 DNS 서버 노릇을 하는 엔진의 주소. */
    static final String DNS_ADDRESS = "172.19.0.2";

    private static final String USER = "tab";

    /** 엔진이 보내는 메시지. */
    sealed interface Event {
        record Hello() implements Event {
        }

        /** @param port 아이폰이 접속해 올 수 있는 포트. 이 앱이 바란 것과 다를 수 있다. */
        record Listening(int port) implements Event {
        }

        /** @param hint 왜 안 되는지 엔진이 짐작한 이유. 없으면 비어 있다. */
        record State(PhoneState phone, String hint) implements Event {
        }

        record Stats(long up, long down) implements Event {
        }

        record Log(String level, String message) implements Event {
        }

        /** 이 앱이 모르는 메시지. 규약에 따라 무시한다. */
        record Unknown() implements Event {
        }
    }

    private EngineProtocol() {
    }

    static String config(LinkSettings settings) {
        boolean phoneComes = settings.wifiMode() == LinkSettings.WifiMode.AIRDROP;
        String fixedAddress = phoneComes || settings.phoneAddress().isEmpty()
                ? "" : settings.phoneAddress() + ":" + settings.port();
        return object("t", "config",
                "port", settings.port(),
                "user", USER,
                "pass", settings.code(),
                "dns", new JSONArray(settings.dns()),
                "dns_ip", DNS_ADDRESS,
                "addr", fixedAddress).toString();
    }

    static String nets(List<Net> nets) {
        JSONArray list = new JSONArray();
        for (Net net : nets) {
            list.put(object("name", net.name(), "addr", net.address(), "prefix", net.prefix()));
        }
        return object("t", "nets", "nets", list).toString();
    }

    /** 아이폰을 찾아가지 말고, 짝을 지은 아이폰이 접속해 오기를 기다리게 한다. */
    static String listen(int port, AirPairing pairing) {
        return object("t", "listen", "port", port, "key", pairing.key(),
                "secret", pairing.secret()).toString();
    }

    /** 이 줄의 바이트에 tun 파일 디스크립터를 붙여 보내야 한다. */
    static String tun(int mtu) {
        return object("t", "tun", "mtu", mtu).toString();
    }

    static String quit() {
        return object("t", "quit").toString();
    }

    static Event parse(String line) throws JSONException {
        JSONObject json = new JSONObject(line);
        return switch (json.optString("t")) {
            case "hello" -> new Event.Hello();
            case "listening" -> new Event.Listening(json.optInt("port"));
            case "state" -> parseState(json);
            case "stats" -> new Event.Stats(json.optLong("up"), json.optLong("down"));
            case "log" -> new Event.Log(json.optString("lvl"), json.optString("msg"));
            default -> new Event.Unknown();
        };
    }

    private static Event parseState(JSONObject json) {
        PhoneState.Kind kind = switch (json.optString("state")) {
            case "idle" -> PhoneState.Kind.IDLE;
            case "searching" -> PhoneState.Kind.SEARCHING;
            case "auth_failed" -> PhoneState.Kind.AUTH_FAILED;
            case "no_internet" -> PhoneState.Kind.NO_INTERNET;
            case "up" -> PhoneState.Kind.UP;
            default -> null;
        };
        if (kind == null) {
            return new Event.Unknown();
        }
        String address = json.optString("addr").replaceFirst(":\\d+$", "");
        String udp = json.optString("udp");
        return new Event.State(
                new PhoneState(kind, address, udp.equals("uot") || udp.equals("assoc")),
                json.optString("msg"));
    }

    private static JSONObject object(Object... keysAndValues) {
        try {
            JSONObject json = new JSONObject();
            for (int i = 0; i < keysAndValues.length; i += 2) {
                json.put((String) keysAndValues[i], keysAndValues[i + 1]);
            }
            return json;
        } catch (JSONException e) {
            throw new IllegalArgumentException(e);
        }
    }
}
