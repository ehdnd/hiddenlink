package app.hiddenlink.lab;

import android.os.SystemClock;
import android.util.Log;

import java.util.Locale;
import java.util.function.Consumer;

/** 시험 기록. 어느 스레드에서나 적을 수 있다. */
final class Report {
    private final StringBuilder text = new StringBuilder();
    private final long started = SystemClock.elapsedRealtime();
    private volatile Consumer<String> listener = line -> { };

    void listen(Consumer<String> newListener) {
        listener = newListener;
    }

    /** 이 기록은 사람이 복사해 남에게 보내므로 기기를 알아볼 수 있는 주소는 지운다. */
    void add(String text) {
        String line = hide(text);
        long ms = SystemClock.elapsedRealtime() - started;
        String entry = String.format(Locale.ROOT, "%02d:%02d.%d %s", ms / 60_000, ms / 1000 % 60, ms / 100 % 10, line);
        synchronized (this.text) {
            this.text.append(entry).append('\n');
        }
        Log.i("HiddenLinkLab", line);
        listener.accept(entry);
    }

    static String hide(String text) {
        return text.replaceAll("\\b(?:[0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}\\b", "(주소)")
                .replaceAll("\\bfe80:[0-9a-fA-F:]*[1-9a-fA-F][0-9a-fA-F:]*", "fe80:(주소)")
                .replaceAll("\\b[23][0-9a-fA-F]{3}:[0-9a-fA-F:]+", "(주소)");
    }

    boolean isEmpty() {
        synchronized (text) {
            return text.length() == 0;
        }
    }

    void title(String line) {
        add("■ " + line);
    }

    @Override
    public String toString() {
        synchronized (text) {
            return text.toString();
        }
    }
}
