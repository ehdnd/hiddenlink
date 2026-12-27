package app.hiddenlink.lab;

import android.net.TrafficStats;

import java.util.Locale;

/**
 * 통로로 들어온 양을 세어 에어드롭 파일의 속도를 잰다. 시스템은 양을 1~2초에 한 번만 새로 알려 주어서, 처음 늘어난 양은
 * 언제부터 들어온 것인지 알 수 없다. 그래서 처음 늘어난 때부터 마지막으로 늘어난 때까지, 그 사이에 더 들어온 것만 센다.
 */
final class Inflow {
    /** 이보다 느리게 들어오면 파일이 아니라 서로를 찾는 신호로 본다. */
    private static final double LEAST_PER_SECOND = 10_000;

    private String link;
    private long total;
    private long changed;
    private boolean isTiming;
    private long start;
    private long end;
    private long bytes;
    private long nanos;

    /** 자주 부를수록 늘어난 때를 정확히 안다. */
    void look(String name) {
        if (!name.equals(link)) {
            skip(name);
            return;
        }
        long now = System.nanoTime();
        long more = TrafficStats.getRxBytes(name) - total;
        if (more == 0) {
            return;
        }
        if (more > LEAST_PER_SECOND * (now - changed) / 1e9) {
            if (isTiming) {
                bytes += more;
            } else {
                isTiming = true;
                start = now;
            }
            end = now;
        }
        total += more;
        changed = now;
    }

    /** 이 앱이 스스로 재는 동안에 들어온 것은 세지 않는다. */
    void skip(String name) {
        nanos += isTiming ? end - start : 0;
        isTiming = false;
        link = name;
        total = TrafficStats.getRxBytes(name);
        changed = System.nanoTime();
        end = changed;
    }

    boolean hasBegun() {
        return bytes > 1_000_000;
    }

    /** 마지막으로 늘어난 뒤로 지난 시간. */
    double quietSeconds() {
        return (System.nanoTime() - end) / 1e9; // 통로가 사라지면 look이 불리지 않는다.
    }

    @Override
    public String toString() {
        double seconds = (nanos + (isTiming ? end - start : 0)) / 1e9;
        return String.format(Locale.ROOT, "%.1fMB, %.0f초, 평균 %s", bytes / 1e6, seconds, Meter.speed(bytes / seconds));
    }
}
