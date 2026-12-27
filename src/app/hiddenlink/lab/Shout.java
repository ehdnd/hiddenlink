package app.hiddenlink.lab;

import java.io.IOException;
import java.net.DatagramPacket;
import java.net.Inet6Address;
import java.net.InetSocketAddress;
import java.net.MulticastSocket;
import java.net.NetworkInterface;
import java.net.SocketTimeoutException;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/**
 * 통로에서 아이폰 하나에게 보낼 길이 막혀 있어도, 그 통로의 모두에게 보내는 꾸러미는 나간다. 아이폰 앱이 그것을 받는지, 답이
 * 얼마 만에 오는지, 얼마나 빨리 보낼 수 있는지 본다. 답은 아이폰이 이 앱에게만 보낸다.
 */
final class Shout {
    /** 아이폰 앱의 LabShout와 맞춘 값. */
    private static final int PORT = 7899;
    private static final byte ASK = 'Q';
    private static final byte ANSWER = 'A';
    private static final byte START_OVER = 'Z';
    private static final Map<String, byte[]> GROUPS = new LinkedHashMap<>();

    static {
        GROUPS.put("모든 기기", new byte[] {(byte) 0xff, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1});
        GROUPS.put("히든링크의 모임", new byte[] {(byte) 0xff, 0x12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x68, 0x6c});
        GROUPS.put("봉주르의 모임", Mdns.GROUP);
    }

    private static final int[] MBITS = {1, 5, 20};
    private static final int SECONDS = 2;
    private static final int QUESTIONS = 10;
    private static final int ANSWER_MS = 500;

    private final NetworkInterface nif;
    private final Report report;

    Shout(NetworkInterface nif, Report report) {
        this.nif = nif;
        this.report = report;
    }

    void run() throws IOException, InterruptedException {
        try (MulticastSocket socket = new MulticastSocket()) {
            socket.setNetworkInterface(nif);
            socket.setTimeToLive(1);
            socket.setSoTimeout(ANSWER_MS);
            socket.setSendBufferSize(1 << 20);
            InetSocketAddress best = null;
            for (Map.Entry<String, byte[]> group : GROUPS.entrySet()) {
                InetSocketAddress to = new InetSocketAddress(Inet6Address.getByAddress(null, group.getValue(), nif.getIndex()), PORT);
                List<Double> times = ask(socket, to);
                report.add("  모두에게 보내기(" + group.getKey() + "): " + QUESTIONS + "번 가운데 " + times.size() + "번 답이 옴"
                        + (times.isEmpty() ? "" : String.format(Locale.ROOT, ", 왕복 %.0fms(%.0f~%.0f)",
                        times.get(times.size() / 2), times.get(0), times.get(times.size() - 1))));
                best = best == null && !times.isEmpty() ? to : best;
            }
            if (best != null) {
                pour(socket, best);
            }
        }
    }

    private List<Double> ask(MulticastSocket socket, InetSocketAddress to) throws IOException {
        List<Double> times = new ArrayList<>();
        for (int id = 1; id <= QUESTIONS; id++) {
            long start = System.nanoTime();
            if (question(socket, to, ASK, id) != null) {
                times.add((System.nanoTime() - start) / 1e6);
            }
        }
        Collections.sort(times);
        return times;
    }

    /** @return 아이폰이 지금까지 받은 양, 답이 없으면 null */
    private static ByteBuffer question(MulticastSocket socket, InetSocketAddress to, byte kind, int id) throws IOException {
        byte[] question = {kind, (byte) id};
        socket.send(new DatagramPacket(question, question.length, to));
        DatagramPacket answer = new DatagramPacket(new byte[64], 64);
        long end = System.nanoTime() + ANSWER_MS * 1_000_000L;
        while (System.nanoTime() < end) {
            try {
                socket.receive(answer);
            } catch (SocketTimeoutException e) {
                return null;
            }
            if (answer.getLength() == 2 + 4 * MBITS.length && answer.getData()[0] == ANSWER && answer.getData()[1] == (byte) id) {
                return ByteBuffer.wrap(answer.getData(), 2, 4 * MBITS.length);
            }
        }
        return null;
    }

    private void pour(MulticastSocket socket, InetSocketAddress to) throws IOException, InterruptedException {
        for (int i = 0; i < 3 && question(socket, to, START_OVER, 0) == null; i++) {
            // 사라질 수 있어 세 번까지 해 본다.
        }
        long[] refused = new long[MBITS.length];
        for (int step = 0; step < MBITS.length; step++) {
            byte[] data = new byte[1200];
            data[0] = (byte) (step + 1); // 몇 번째 속도인지
            DatagramPacket packet = new DatagramPacket(data, data.length, to);
            long start = System.nanoTime();
            long sent = 0;
            for (long passed = 0; passed < SECONDS * 1_000_000_000L; passed = System.nanoTime() - start) {
                for (; sent < passed * MBITS[step] / 8000; sent += data.length) {
                    try {
                        socket.send(packet);
                    } catch (IOException e) {
                        refused[step] += data.length;
                    }
                }
                Thread.sleep(1);
            }
        }
        ByteBuffer got = null;
        for (int id = 1; id <= QUESTIONS && got == null; id++) {
            got = question(socket, to, ASK, id);
        }
        if (got == null) {
            report.add("  모두에게 쏟은 뒤에는 답이 오지 않음");
            return;
        }
        for (int step = 0; step < MBITS.length; step++) {
            long bytes = got.getInt() & 0xffffffffL;
            report.add(String.format(Locale.ROOT, "  모두에게 %dMbit/s로 쏟음: %dKB 가운데 %dKB가 닿음, %.1fMbit/s%s", MBITS[step],
                    MBITS[step] * 1000L / 8 * SECONDS, bytes / 1000, bytes * 8 / 1e6 / SECONDS,
                    refused[step] == 0 ? "" : ", 시스템이 " + refused[step] / 1000 + "KB를 거절"));
        }
    }
}
