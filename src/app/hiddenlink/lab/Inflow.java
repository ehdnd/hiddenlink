package app.hiddenlink.lab;

import android.net.TrafficStats;

import java.util.Locale;

/**
 * 통로로 들어온 양을 세어 에어드롭 파일의 속도를 잰다. 시스템은 양을 1~2초씩 묶어 알려 주므로 처음 늘어난 때부터 마지막으로
 * 늘어난 때까지로 나눈다.
 */
final class Inflow {
    /** 이보다 느리게 들어오면 파일이 아니라 서로를 찾는 신호로 본다. */
    private static final double LEAST_PER_SECOND = 10_000;

    private String link;
    private long total;
    private long time;
    private long bytes;
    private long start;
    private long end;

    /** 1초마다 부른다. */
    void look(String name) {
        long before = total;
        long since = time;
        boolean same = name.equals(link);
        reset(name);
        if (same && total - before > LEAST_PER_SECOND * (time - since) / 1e9) {
            start = bytes == 0 ? since : start;
            bytes += total - before;
            end = time;
        }
    }

    /** 이 앱이 스스로 잰 동안에 들어온 것은 세지 않는다. */
    void skip(String name) {
        long since = time;
        reset(name);
        start += time - since;
        end += time - since;
    }

    private void reset(String name) {
        link = name;
        total = TrafficStats.getRxBytes(name);
        time = System.nanoTime();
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
        double seconds = (end - start) / 1e9;
        return String.format(Locale.ROOT, "%.1fMB, %.0f초, 평균 %s", bytes / 1e6, seconds, Meter.speed(bytes / seconds));
    }
}
