package app.hiddenlink.tab;

import java.util.ArrayList;
import java.util.List;

/**
 * 숨김 Wi-Fi가 켜져 있는 인터페이스. 시스템이 그 이름을 알려 준다.
 *
 * 시스템의 네트워크 목록에 없는 사설 주소가 모두 숨김 Wi-Fi의 것은 아니다. 켜져 있기만 한 셀룰러 인터페이스도 그렇게 보인다.
 * 그것까지 치면 숨김 Wi-Fi의 주소가 사라져도 모른다.
 */
final class ApInterface {
    private String name; // 듣지 못했으면 null
    /** 주소까지 본 적이 있는 이름. 이름과 주소가 다른 인터페이스에 있는 기기에서는 이름을 쓰지 않는다. */
    private String confirmed;

    /** @param name 숨김 Wi-Fi가 꺼졌으면 null */
    void changed(String name) {
        this.name = name;
    }

    /** {@code found} 가운데 숨김 Wi-Fi의 것. 가릴 수 없으면 모두이다. */
    List<Net> own(List<Net> found) {
        List<Net> own = new ArrayList<>(found);
        own.removeIf(net -> !net.name().equals(name));
        if (!own.isEmpty()) {
            confirmed = name;
        }
        return name != null && name.equals(confirmed) ? own : found;
    }
}
