package app.hiddenlink.lab;

import android.os.Process;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.Closeable;
import java.io.IOException;
import java.net.DatagramPacket;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.MulticastSocket;
import java.net.NetworkInterface;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

/**
 * 아이폰에게 UDP 꾸러미 몇 개를 한꺼번에 보내 달라고 하고, 언제 몇 개가 닿는지 본다. 하나에 걸리는 시간이 크기에 따라 어떻게
 * 달라지는지, 겹쳐서 오는지, 얼마나 띄엄띄엄 오는지를 보면 아이폰의 전파가 왜 느린지 알 수 있다.
 */
final class Burst extends Thread implements Closeable {
    static final int PORT = 7898;
    /** 모두에게 보내는 주소: 모든 기기, 히든링크의 모임, 봉주르의 모임. */
    static final String[] GROUPS = {"ff02::1", "ff12::686c", "ff02::fb"};

    private static final int MOST = 20_000;
    /** 이만큼까지는 간격과 닿지 않은 것을 하나하나 적는다. */
    private static final int SHORT = 100;
    private static final long QUIET_MS = 700;
    private static final long LONGEST_MS = 12_000;
    private static final int ASK_MS = 20_000;
    private static final double[] GAPS = {0.5, 2, 5, 10, 20, 50, 100, 300};

    private final MulticastSocket socket;
    private final long[] times = new long[MOST];
    private final int[] numbers = new int[MOST];
    private int count;
    private int expected;
    private volatile boolean closed;

    /** 결과. perPacketMs는 잃어버린 것까지 쳐서 하나에 걸린 시간이고, 알 수 없으면 0이다. */
    record Result(String line, int sent, int arrived, double perPacketMs, double bitsPerSecond) {
    }

    Burst(NetworkInterface nif) throws IOException {
        super("burst");
        socket = new MulticastSocket(null);
        socket.setReuseAddress(true);
        socket.bind(new InetSocketAddress(PORT));
        socket.setReceiveBufferSize(8 << 20);
        for (String group : GROUPS) {
            socket.joinGroup(new InetSocketAddress(InetAddress.getByName(group), PORT), nif);
        }
        setDaemon(true);
        start();
    }

    @Override
    public void close() {
        closed = true;
        socket.close();
    }

    @Override
    public void run() {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY);
        DatagramPacket packet = new DatagramPacket(new byte[2048], 2048);
        while (!closed) {
            try {
                packet.setLength(2048);
                socket.receive(packet);
            } catch (IOException e) {
                return; // 닫혔다.
            }
            long now = System.nanoTime();
            if (packet.getLength() < 6) {
                continue;
            }
            ByteBuffer data = ByteBuffer.wrap(packet.getData());
            synchronized (this) {
                if ((data.getShort() & 0xffff) == expected && count < MOST) {
                    numbers[count] = data.getInt();
                    times[count++] = now;
                }
            }
        }
    }

    /**
     * @param group   모두에게 보내게 할 때 그 주소, 탭에게만 보내게 할 때는 null
     * @param service 아이폰의 SO_NET_SERVICE_TYPE
     * @param way     아이폰이 보내는 방법: socket, connected, network
     */
    Result run(Phone phone, String name, String group, int service, int size, int amount, String way) throws IOException, InterruptedException {
        synchronized (this) {
            expected = expected % 0xffff + 1;
            count = 0;
        }
        JSONObject answer;
        try {
            JSONObject order = new JSONObject().put("do", "burst").put("id", expected).put("count", amount).put("size", size)
                    .put("service", service).put("port", PORT).put("way", way);
            if (group != null) {
                order.put("group", group);
            }
            answer = phone.ask(order, ASK_MS);
        } catch (JSONException e) {
            throw new AssertionError(e);
        }
        int sent = answer.optInt("sent");
        long end = System.nanoTime() + LONGEST_MS * 1_000_000;
        long quietSince = System.nanoTime();
        int before = -1;
        while (System.nanoTime() < end) {
            int now = arrived();
            if (now != before) {
                before = now;
                quietSince = System.nanoTime();
            }
            if (System.nanoTime() - quietSince > (now >= sent ? 100 : QUIET_MS) * 1_000_000) {
                break;
            }
            Thread.sleep(20);
        }
        return describe(name, size, amount, answer);
    }

    private synchronized int arrived() {
        return count;
    }

    private synchronized Result describe(String name, int size, int amount, JSONObject answer) {
        int sent = answer.optInt("sent");
        boolean[] seen = new boolean[Math.max(amount, 1)];
        int unique = 0;
        int first = -1; // 처음 닿은 것과 마지막으로 닿은 것의 자리
        int last = -1;
        int[] gaps = new int[GAPS.length + 1];
        StringBuilder all = new StringBuilder();
        int late = 0;
        for (int i = 0; i < count; i++) {
            if (numbers[i] < 0 || numbers[i] >= seen.length || seen[numbers[i]]) {
                continue;
            }
            seen[numbers[i]] = true;
            unique++;
            if (last >= 0) {
                double gap = (times[i] - times[last]) / 1e6;
                int place = 0;
                while (place < GAPS.length && gap >= GAPS[place]) {
                    place++;
                }
                gaps[place]++;
                all.append(String.format(Locale.ROOT, gap < 100 ? " %.1f" : " %.0f", gap));
                late += numbers[i] < numbers[last] ? 1 : 0;
            }
            first = first < 0 ? i : first;
            last = i;
        }
        double ms = unique < 2 ? 0 : (times[last] - times[first]) / 1e6;
        int span = unique < 2 ? 0 : numbers[last] - numbers[first];
        double each = span > 0 ? ms / span : 0;
        double speed = ms > 0 ? (unique - 1) * size * 8 / (ms / 1000) : 0;
        StringBuilder line = new StringBuilder(String.format(Locale.ROOT, "%s, %d바이트 %d개: ", name, size, amount));
        String error = answer.optString("error");
        if (sent < amount || !error.isEmpty()) {
            line.append("아이폰이 ").append(sent).append("개만 보냄").append(error.isEmpty() ? "" : "(" + error + ")").append(", ");
        }
        line.append(unique).append("개 닿음");
        if (count > unique) {
            line.append("(겹친 것 ").append(count - unique).append(")");
        }
        if (ms > 0) {
            line.append(String.format(Locale.ROOT, ", %.0fms, 하나에 %.2fms, %s", ms, each, Meter.speed(speed / 8)));
            line.append(", 간격").append(amount <= SHORT ? all : " " + histogram(gaps));
        }
        if (late > 0) {
            line.append(", 순서가 바뀐 것 ").append(late);
        }
        if (unique > 0 && unique < sent && sent <= SHORT) {
            line.append(", 닿은 것은 1: ");
            for (int i = 0; i < sent; i++) {
                line.append(seen[i] ? '1' : '0');
            }
        }
        if (answer.optInt("full") > 0) {
            line.append(", 아이폰의 줄이 ").append(answer.optInt("full")).append("번 참");
        }
        return new Result(line.toString(), sent, unique, each, speed);
    }

    private static String histogram(int[] gaps) {
        List<String> parts = new ArrayList<>();
        for (int i = 0; i < gaps.length; i++) {
            if (gaps[i] > 0) {
                parts.add((i < GAPS.length ? "~" + (GAPS[i] < 1 ? "0.5" : String.valueOf((int) GAPS[i])) : "300~") + "ms " + gaps[i]);
            }
        }
        return String.join(" / ", parts);
    }
}
