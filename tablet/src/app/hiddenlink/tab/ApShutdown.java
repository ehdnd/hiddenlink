package app.hiddenlink.tab;

/**
 * 시스템이 숨김 Wi-Fi를 다 껐는지 안다.
 *
 * 꺼 달라고 한 뒤에도 시스템은 잠깐 더 정리한다. 그사이에 새로 켜 달라고 하면, 옛 Wi-Fi가 다 꺼졌다는 소식이 새 요청의 실패로
 * 올 때가 있다. 그래서 다 꺼진 뒤에 켜 달라고 한다.
 */
final class ApShutdown {
    /** 다 껐다는 소식을 놓쳤어도 이만큼만 기다린다. */
    private static final long LIMIT_MS = 5_000;

    private boolean on;
    private long closedMs;

    /** @param on 시스템이 알린 것: 켜져 있거나, 켜지거나 꺼지는 중인가 */
    void changed(boolean on) {
        this.on = on;
    }

    /** 앱이 새로 켜 달라고 한다. 이때도 켜져 있는 것은 다른 앱의 것이니 기다리지 않는다. */
    void requested() {
        on = false;
    }

    /** 앱이 꺼 달라고 했거나, 켜지 못했다는 답을 들었다. */
    void closed(long nowMs) {
        closedMs = nowMs;
    }

    boolean on() { return on; }

    boolean isGoingOn(long nowMs) {
        return on && nowMs - closedMs < LIMIT_MS;
    }
}
