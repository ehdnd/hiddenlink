package app.hiddenlink.tab;

/**
 * 이 앱이 끈 숨김 Wi-Fi를 시스템도 다 껐는지 기억한다.
 *
 * 꺼 달라고 한 뒤에도 시스템은 잠깐 더 정리한다. 그사이에 새로 켜 달라고 하면 옛 Wi-Fi가 꺼졌다는 소식이 새 요청의 실패로
 * 오고, 시스템이 새로 켠 Wi-Fi는 주인 없이 남는다. 그래서 다 꺼진 뒤에 켠다.
 */
final class ApShutdown {
    /** 다 껐다는 소식이 없어도 이만큼만 기다린다. */
    private static final long LIMIT_MS = 5_000;

    private boolean on; // 시스템에서 켜져 있거나, 켜지거나 꺼지는 중이다
    private long closedMs;

    void requested() {
        on = true;
    }

    void closed(long nowMs) {
        closedMs = nowMs;
    }

    void finished() {
        on = false;
    }

    boolean isGoingOn(long nowMs) {
        return on && nowMs - closedMs < LIMIT_MS;
    }
}
