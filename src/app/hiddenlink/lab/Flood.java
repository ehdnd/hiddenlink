package app.hiddenlink.lab;

import java.util.Locale;

/** 아이폰이 속도를 올려 가며 쏟는 UDP가 얼마나 닿는지 센다. 꾸러미의 첫 바이트가 몇 번째 속도인지 알려 준다. */
final class Flood {
    /** 아이폰 앱의 LabNetwork와 맞춘 값. 속도마다 2초씩 보낸다. */
    private static final int[] MBITS = {5, 20, 60};
    private static final int SECONDS = 2;

    private final long[] bytes = new long[MBITS.length];
    private int latest = -1;
    private long first; // 지금 속도의 첫 꾸러미와 마지막 꾸러미가 온 때
    private long last;

    /** @return 한 속도가 끝나고 다음 것이 시작되었으면 끝난 것의 결과, 아니면 null */
    synchronized String add(byte[] data, int length) {
        int step = data[0] - 1;
        if (length == 0 || step < 0 || step >= MBITS.length) {
            return null;
        }
        String finished = step == latest ? null : finish();
        last = System.nanoTime();
        first = step == latest ? first : last;
        latest = step;
        bytes[step] += length;
        return finished;
    }

    /** 지금 세고 있던 속도의 결과. 세던 것이 없으면 null */
    synchronized String finish() {
        if (latest < 0) {
            return null;
        }
        long got = bytes[latest];
        long sent = MBITS[latest] * 1_000_000L / 8 * SECONDS;
        double seconds = Math.max(0.1, (last - first) / 1e9); // 밀려서 늦게 온 것이 있으면 2초보다 길다.
        String line = String.format(Locale.ROOT, "아이폰이 %dMbit/s로 쏟은 UDP: %dKB 가운데 %dKB가 닿음, %.1f초 동안 %.1fMbit/s",
                MBITS[latest], sent / 1000, got / 1000, seconds, got * 8 / 1e6 / seconds);
        bytes[latest] = 0;
        latest = -1;
        return line;
    }
}
