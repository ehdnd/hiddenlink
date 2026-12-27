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
    private boolean device;

    void listen(Consumer<String> newListener) {
        listener = newListener;
    }

    /** 주소와 이름을 적지 않는 것은 부르는 쪽의 몫이다. 이 기록은 사람이 복사해 남에게 보낸다. */
    void add(String line) {
        long ms = SystemClock.elapsedRealtime() - started;
        String entry = String.format(Locale.ROOT, "%02d:%02d.%d %s", ms / 60_000, ms / 1000 % 60, ms / 100 % 10, line);
        synchronized (text) {
            text.append(entry).append('\n');
        }
        Log.i("HiddenLinkLab", line);
        listener.accept(entry);
    }

    /** 이 탭이 어떤 기기인지는 한 번만 적는다. 처음 부를 때만 false다. */
    boolean hasDevice() {
        boolean had = device;
        device = true;
        return had;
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
