package app.hiddenlink.tab;

import java.util.Locale;

/** 얼마 동안 오간 양과, 그 가운데 가장 빨랐던 1초. */
final class Traffic {
    private long up;
    private long down;
    private long bestUp;
    private long bestDown;

    /** 1초 동안 오간 양을 보탠다. */
    void add(SpeedMeter.Speed second) {
        up += second.up();
        down += second.down();
        bestUp = Math.max(bestUp, second.up());
        bestDown = Math.max(bestDown, second.down());
    }

    boolean isEmpty() {
        return up == 0 && down == 0;
    }

    @Override
    public String toString() {
        return "받음 " + megabytes(down) + "(가장 빠를 때 " + SpeedMeter.format(bestDown)
                + "), 보냄 " + megabytes(up) + "(가장 빠를 때 " + SpeedMeter.format(bestUp) + ")";
    }

    static String megabytes(long bytes) {
        return String.format(Locale.ROOT, "%.1f MB", bytes / 1e6);
    }
}
