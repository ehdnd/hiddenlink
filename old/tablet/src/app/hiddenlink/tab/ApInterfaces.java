package app.hiddenlink.tab;

import java.util.ArrayList;
import java.util.List;
import java.util.Set;

/** 탭의 네트워크 인터페이스 가운데 탭이 직접 만든 Wi-Fi만 골라낸다. */
final class ApInterfaces {
    private static final int SMALLEST_USABLE_NETWORK = 30;

    /** 인터페이스의 IPv4 주소 하나. */
    record Candidate(String name, boolean up, boolean loopback, boolean pointToPoint,
                     String address, boolean siteLocal, int prefix) {
    }

    private ApInterfaces() {
    }

    /** @param upstream 인터넷 쪽 연결(일반 Wi-Fi, LTE, VPN)로 쓰이는 인터페이스 이름 */
    static List<Net> select(List<Candidate> candidates, Set<String> upstream) {
        List<Net> nets = new ArrayList<>();
        for (Candidate c : candidates) {
            if (c.up() && !c.loopback() && !c.pointToPoint() && c.siteLocal()
                    && c.prefix() > 0 && c.prefix() <= SMALLEST_USABLE_NETWORK
                    && !upstream.contains(c.name())) {
                nets.add(new Net(c.name(), c.address(), c.prefix()));
            }
        }
        return nets;
    }
}
