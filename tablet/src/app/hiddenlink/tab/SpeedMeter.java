package app.hiddenlink.tab;

import java.util.Locale;

/** 엔진이 알려 주는 누적 바이트 수로 속도를 낸다. */
final class SpeedMeter {
    private static final long IDLE_AFTER_MS = 2_500;

    /** 초당 바이트 수. */
    record Speed(long up, long down) {
        static final Speed ZERO = new Speed(0, 0);
    }

    private long lastMs;
    private long lastUp;
    private long lastDown;
    private Speed speed = Speed.ZERO;

    /** 엔진은 변화가 있을 때 1초에 한 번 보내므로, 직전 값과의 차이가 곧 초당 속도다. */
    void update(long nowMs, long up, long down) {
        speed = new Speed(Math.max(0, up - lastUp), Math.max(0, down - lastDown));
        lastMs = nowMs;
        lastUp = up;
        lastDown = down;
    }

    /** 마지막으로 잰 속도. 한동안 소식이 없었으면 0. */
    Speed current(long nowMs) {
        return nowMs - lastMs < IDLE_AFTER_MS ? speed : Speed.ZERO;
    }

    static String format(long bytesPerSecond) {
        if (bytesPerSecond < 1_000_000) {
            return (bytesPerSecond + 500) / 1_000 + " KB/s";
        }
        return String.format(Locale.ROOT, "%.1f MB/s", bytesPerSecond / 1e6);
    }
}
