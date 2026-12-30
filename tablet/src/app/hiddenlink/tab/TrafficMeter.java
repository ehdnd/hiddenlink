package app.hiddenlink.tab;

import java.util.Locale;

/** 엔진이 알려 주는 누적 바이트 수로 속도와 지금까지 오간 양을 낸다. */
final class TrafficMeter {
    private static final long IDLE_AFTER_MS = 2_500;

    /**
     * @param up    초당 보낸 바이트 수
     * @param down  초당 받은 바이트 수
     * @param total 연결을 시작한 뒤로 보내고 받은 바이트 수
     */
    record Traffic(long up, long down, long total) {
        static final Traffic NONE = new Traffic(0, 0, 0);
    }

    private long lastMs;
    private long lastUp;
    private long lastDown;
    private Traffic traffic = Traffic.NONE;

    /** 엔진은 변화가 있을 때 1초에 한 번 보내므로, 직전 값과의 차이가 곧 초당 속도다. */
    void update(long nowMs, long up, long down) {
        long sent = up - lastUp;
        long received = down - lastDown;
        traffic = new Traffic(sent, received, traffic.total() + sent + received);
        lastMs = nowMs;
        lastUp = up;
        lastDown = down;
    }

    /** 다시 실행한 엔진은 0부터 센다. */
    void restart() {
        lastUp = 0;
        lastDown = 0;
        traffic = new Traffic(0, 0, traffic.total());
    }

    /** 한동안 소식이 없었으면 속도는 0이다. */
    Traffic current(long nowMs) {
        return nowMs - lastMs < IDLE_AFTER_MS ? traffic : new Traffic(0, 0, traffic.total());
    }

    static String format(long bytes) {
        if (bytes < 1_000_000) {
            return (bytes + 500) / 1_000 + " KB";
        }
        if (bytes < 1_000_000_000) {
            return String.format(Locale.ROOT, "%.1f MB", bytes / 1e6);
        }
        return String.format(Locale.ROOT, "%.2f GB", bytes / 1e9);
    }
}
