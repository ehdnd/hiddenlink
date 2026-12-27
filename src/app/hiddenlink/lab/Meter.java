package app.hiddenlink.lab;

import java.io.Closeable;
import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.Arrays;
import java.util.Locale;

/**
 * 아이폰의 LabResponder와 규칙을 맞춘다. 통로 하나의 왕복 시간과 속도를 재고, 오간 데이터가 한 바이트도 틀리지 않았는지 본다.
 */
final class Meter implements Closeable {
    private static final int FIRST = 24 * 1024;
    private static final int MOST = 48 << 20;
    private static final long STALL_MS = 15_000;

    private final InputStream in;
    private final OutputStream out;
    private final int unit;
    private final Watchdog watchdog;

    /** @param unit 한 번에 쓸 바이트. 블루투스에서는 이것이 패킷 하나가 된다. */
    Meter(InputStream in, OutputStream out, int unit, Closeable link) {
        this.in = in;
        this.out = out;
        this.unit = unit;
        watchdog = new Watchdog(STALL_MS, link);
    }

    @Override
    public void close() {
        watchdog.close();
    }

    /** 왕복 시간, 받기, 보내기를 차례로 재서 한 줄로 돌려준다. */
    String all(long targetMs) throws IOException {
        return roundTrips(12) + ", 받기 " + speed(downloadRate(targetMs)) + ", 보내기 " + speed(uploadRate(targetMs));
    }

    String roundTrips(int count) throws IOException {
        double[] times = new double[count];
        try (Closeable ignored = watchdog.watch()) {
            for (int i = 0; i < count; i++) {
                long start = System.nanoTime();
                out.write(new byte[] {'E', (byte) i});
                out.flush();
                if (read() != (i & 0xff)) {
                    throw new IOException("왕복 시험의 답이 다름");
                }
                times[i] = (System.nanoTime() - start) / 1e6;
            }
        }
        Arrays.sort(times);
        return String.format(Locale.ROOT, "왕복 %.0fms(%.0f~%.0f)", times[count / 2], times[0], times[count - 1]);
    }

    /** 이 시간쯤 걸릴 만큼을 받아 본다. 초당 바이트를 돌려준다. */
    double downloadRate(long targetMs) throws IOException {
        try (Closeable ignored = watchdog.watch()) {
            return download(size(download(FIRST), targetMs));
        }
    }

    double uploadRate(long targetMs) throws IOException {
        try (Closeable ignored = watchdog.watch()) {
            return upload(size(upload(FIRST), targetMs));
        }
    }

    private static int size(double bytesPerSecond, long targetMs) {
        return (int) Math.max(FIRST, Math.min(MOST, bytesPerSecond * targetMs / 1000));
    }

    private double download(int size) throws IOException {
        long start = System.nanoTime();
        out.write(command('D', size));
        out.flush();
        byte[] buffer = new byte[64 * 1024];
        for (int got = 0; got < size; ) {
            int count = in.read(buffer, 0, Math.min(buffer.length, size - got));
            if (count < 0) {
                throw new EOFException("받다가 끊김, " + size + "바이트 가운데 " + got);
            }
            for (int i = 0; i < count; i++) {
                if (buffer[i] != pattern(got + i)) {
                    throw new IOException("받은 데이터가 틀림, " + size + "바이트 가운데 " + (got + i) + "번째");
                }
            }
            got += count;
            watchdog.feed();
        }
        return size / ((System.nanoTime() - start) / 1e9);
    }

    private double upload(int size) throws IOException {
        long start = System.nanoTime();
        out.write(command('U', size));
        byte[] piece = new byte[unit];
        for (int sent = 0; sent < size; ) {
            int count = Math.min(unit, size - sent);
            for (int i = 0; i < count; i++) {
                piece[i] = pattern(sent + i);
            }
            out.write(piece, 0, count);
            sent += count;
            watchdog.feed();
        }
        out.flush();
        if (read() != 'K') {
            throw new IOException("보내기 시험의 답이 다름");
        }
        int wrong = read() << 24 | read() << 16 | read() << 8 | read();
        if (wrong != -1) {
            throw new IOException("보낸 데이터가 틀림, " + size + "바이트 가운데 " + wrong + "번째");
        }
        return size / ((System.nanoTime() - start) / 1e9);
    }

    private int read() throws IOException {
        int value = in.read();
        if (value < 0) {
            throw new EOFException("답을 기다리다 끊김");
        }
        watchdog.feed();
        return value;
    }

    private static byte[] command(char name, int size) {
        return new byte[] {(byte) name, (byte) (size >> 24), (byte) (size >> 16), (byte) (size >> 8), (byte) size};
    }

    static byte pattern(int index) {
        return (byte) (index * 31 + (index >> 8));
    }

    static String speed(double bytesPerSecond) {
        double kilobits = bytesPerSecond * 8 / 1000;
        return kilobits < 10_000 ? String.format(Locale.ROOT, "%.0fkbit/s", kilobits)
                : String.format(Locale.ROOT, "%.0fMbit/s", kilobits / 1000);
    }

    /** 재는 동안에만, 정해진 시간 넘게 아무 일도 없으면 통로를 닫는다. 블루투스 소켓의 읽기는 시간 제한을 걸 수 없다. */
    private static final class Watchdog extends Thread implements Closeable {
        private final long limitMs;
        private final Closeable link;
        private volatile long fed;
        private volatile boolean watching;
        private volatile boolean over;

        Watchdog(long limitMs, Closeable link) {
            super("watchdog");
            this.limitMs = limitMs;
            this.link = link;
            setDaemon(true);
            start();
        }

        /** 돌려준 것을 닫을 때까지 지켜본다. */
        Closeable watch() {
            feed();
            watching = true;
            return () -> watching = false;
        }

        void feed() {
            fed = System.nanoTime();
        }

        @Override
        public void close() {
            over = true;
            interrupt();
        }

        @Override
        public void run() {
            while (!over) {
                try {
                    if (watching && System.nanoTime() - fed > limitMs * 1_000_000) {
                        over = true;
                        link.close();
                    }
                    Thread.sleep(500);
                } catch (InterruptedException | IOException e) {
                    // 끝내라는 뜻이거나 이미 닫힌 것이다.
                }
            }
        }
    }
}
