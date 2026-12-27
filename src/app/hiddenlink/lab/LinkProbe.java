package app.hiddenlink.lab;

import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;

import java.io.Closeable;
import java.io.FileDescriptor;
import java.io.IOException;
import java.net.DatagramPacket;
import java.net.Inet6Address;
import java.net.InetSocketAddress;
import java.net.MulticastSocket;
import java.net.NetworkInterface;
import java.net.Socket;
import java.net.SocketTimeoutException;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeSet;
import java.util.concurrent.locks.ReentrantLock;

/** 새로 생긴 통로 하나를 맡아, 그 너머의 아이폰 앱을 찾고 말을 걸어 본다. */
final class LinkProbe extends Thread implements Closeable {
    /** 아이폰 앱이 기다리는 곳. 앞의 것은 기기끼리 잇는 와이파이를 켠 것이고, 뒤의 것은 견주어 보기 위한 보통 것이다. */
    private static final int[] PHONE_PORTS = {7898, 7899};
    /** 두 방향을 한꺼번에 재면 서로 느려지므로 이것을 쥐고 잰다. */
    private static final ReentrantLock MEASURING = new ReentrantLock();
    /** 연결을 재는 데 방해되지 않게, UDP를 쏟아 달라는 알림은 이만큼 지난 뒤에 낸다. */
    private static final long FLOOD_AFTER_MS = 12_000;

    private static final int CONNECT_MS = 5_000;
    private static final int MOST_PHONES = 4;
    private static final byte[] SOMEBODY = {(byte) 0xfe, (byte) 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9};

    private final NetworkInterface nif;
    private final Inet6Address own;
    private final Report report;
    private final Shell shell;
    private final Map<Inet6Address, Set<String>> answers = Collections.synchronizedMap(new LinkedHashMap<>());
    private final Set<String> talked = Collections.synchronizedSet(new TreeSet<>());
    private volatile boolean closed;
    private volatile String speed;

    LinkProbe(NetworkInterface nif, Inet6Address own, Report report, Shell shell) {
        super("probe " + nif.getName());
        this.nif = nif;
        this.own = own;
        this.report = report;
        this.shell = shell;
        setDaemon(true);
    }

    @Override
    public void close() {
        closed = true;
    }

    boolean hasPhone() {
        return !answers.isEmpty();
    }

    String summary() {
        return "통로 " + nif.getName() + " 정리: 아이폰 " + answers.size() + "대가 이름에 답함, 말을 건 결과 "
                + (talked.isEmpty() ? "없음" : String.join(" / ", talked)) + (speed == null ? "" : ", " + speed);
    }

    @Override
    public void run() {
        // 5353번에서는 모두에게 하는 답을, 다른 번호에서는 나에게만 하는 답을 받는다.
        try (MulticastSocket shared = open(Mdns.PORT); MulticastSocket mine = open(0)) {
            InetSocketAddress group = new InetSocketAddress(scoped(Mdns.GROUP), Mdns.PORT);
            shared.joinGroup(group, nif);
            byte[] question = Mdns.question(false, Mdns.PHONE, Mdns.AIRDROP);
            byte[] direct = Mdns.question(true, Mdns.PHONE, Mdns.AIRDROP);
            byte[] hello = Mdns.announcement(own.getAddress(), AirDropTest.PORT, Mdns.TABLET_TCP);
            byte[] helloFlood = Mdns.announcement(own.getAddress(), AirDropTest.PORT, Mdns.TABLET_TCP, Mdns.TABLET_UDP);
            String way = null;
            boolean flood = false;
            long start = System.nanoTime();
            for (int round = 0; !closed; round++) {
                String error = wayTo(scoped(SOMEBODY));
                if (!error.equals(way)) {
                    report.add("  이 앱이 " + nif.getName() + "으로 보낼 길: " + error);
                    way = error;
                }
                try {
                    (round % 2 == 0 ? shared : mine).send(new DatagramPacket(round % 2 == 0 ? question : direct, question.length, group));
                    flood |= System.nanoTime() - start > FLOOD_AFTER_MS * 1_000_000 && !MEASURING.isLocked();
                    byte[] announcement = flood ? helloFlood : hello;
                    shared.send(new DatagramPacket(announcement, announcement.length, group));
                } catch (IOException e) {
                    if (round % 20 == 0) {
                        report.add("  이름 묻기: 보내지 못함, " + e.getMessage());
                    }
                }
                listen(shared);
                listen(mine);
            }
        } catch (IOException e) {
            report.add("  이름 묻기: 소켓을 열지 못함, " + e.getMessage());
        }
    }

    private MulticastSocket open(int port) throws IOException {
        MulticastSocket socket = new MulticastSocket(null);
        socket.setReuseAddress(true);
        socket.bind(new InetSocketAddress(port));
        socket.setNetworkInterface(nif);
        socket.setTimeToLive(255);
        socket.setSoTimeout(250);
        return socket;
    }

    private void listen(MulticastSocket socket) throws IOException {
        DatagramPacket packet = new DatagramPacket(new byte[9000], 9000);
        while (!closed) {
            try {
                socket.receive(packet);
            } catch (SocketTimeoutException e) {
                return;
            }
            if (packet.getAddress() instanceof Inet6Address from && from.isLinkLocalAddress() && !from.equals(own)
                    && from.getScopeId() == nif.getIndex()) {
                heard(from, packet);
            }
        }
    }

    private void heard(Inet6Address from, DatagramPacket packet) {
        List<Mdns.Entry> entries;
        try {
            entries = Mdns.read(packet.getData(), packet.getLength());
        } catch (IOException e) {
            return;
        }
        Set<String> services = new TreeSet<>();
        for (Mdns.Entry entry : entries) {
            if (entry.isPointer() && (entry.name().equals(Mdns.PHONE) || entry.name().equals(Mdns.AIRDROP))) {
                services.add(entry.name());
            }
        }
        if (services.isEmpty()) {
            return;
        }
        Set<String> known = answers.get(from);
        if (known == null && answers.size() < MOST_PHONES) {
            answers.put(from, services);
            int number = answers.size();
            report.add("  " + number + "번 기기가 이름에 답함: " + services);
            Thread talk = new Thread(() -> talk(from, number), "talk");
            talk.setDaemon(true);
            talk.start();
        } else if (known != null && known.addAll(services)) {
            report.add("  또 답함: " + known);
        }
    }

    /** 여러 번 말을 걸어 보고, 한 번이라도 이어지면 속도를 잰 다음 통로가 사라질 때까지 말을 주고받는다. */
    private void talk(Inet6Address phone, int number) {
        for (int round = 0; !closed; round++) {
            for (int port : PHONE_PORTS) {
                try (Socket socket = new Socket()) {
                    socket.setTcpNoDelay(true);
                    String error = connect(socket, phone, port);
                    if (talked.add(number + "번 기기 " + port + ": " + (error == null ? "이어짐" : error))) {
                        report.add("  " + number + "번 기기의 " + port + "에 연결: " + (error == null ? "이어짐!" : error));
                    }
                    if (error == null) {
                        measure(socket);
                    }
                } catch (IOException | InterruptedException e) {
                    report.add("  " + number + "번 기기와 이야기하다 끊김: " + e.getMessage());
                }
            }
            if (round == 0 && shell != null) {
                asShell(phone, number);
            }
            pause(5_000);
        }
    }

    private void measure(Socket socket) throws IOException, InterruptedException {
        try (Meter meter = new Meter(socket.getInputStream(), socket.getOutputStream(), 64 * 1024, socket)) {
            if (speed == null) {
                speed = alone(() -> meter.all(4_000));
                report.add("    " + speed);
            }
            long start = System.nanoTime();
            for (int round = 1; !closed; round++) {
                String times = meter.roundTrips(5);
                if (round % 10 == 0) {
                    report.add("    " + (System.nanoTime() - start) / 1_000_000_000L + "초째 이어져 있음, " + times);
                }
                Thread.sleep(1_000);
            }
        }
    }

    interface Measurement {
        String run() throws IOException;
    }

    static String alone(Measurement measurement) throws IOException {
        MEASURING.lock();
        try {
            return measurement.run();
        } finally {
            MEASURING.unlock();
        }
    }

    private static String connect(Socket socket, Inet6Address phone, int port) {
        long start = System.nanoTime();
        try {
            socket.connect(new InetSocketAddress(phone, port), CONNECT_MS);
            return null;
        } catch (SocketTimeoutException e) {
            return "답이 없음";
        } catch (IOException e) {
            String name = e.getCause() instanceof ErrnoException cause ? OsConstants.errnoName(cause.errno) : e.getMessage();
            return name + ((System.nanoTime() - start) / 1_000_000 > 1_000 ? " (늦게)" : "");
        }
    }

    /** 앱에는 막혀 있어도 셸에는 열려 있을 수 있다. */
    private void asShell(Inet6Address phone, int number) {
        String address = phone.getHostAddress();
        int zone = address.indexOf('%');
        String target = (zone < 0 ? address : address.substring(0, zone)) + "%" + nif.getName();
        try {
            for (int port : PHONE_PORTS) {
                String answer = shell.run("printf 'E\\007' | timeout 6 nc -6 -w 4 " + target + " " + port + " 2>&1 | od -An -c | head -3");
                report.add("  셸이 " + number + "번 기기의 " + port + "에 연결: " + (answer.contains("\\a") ? "이어짐!" : answer.replaceAll("\\s+|\\\\n", "")));
            }
            shell.run("ip -6 neigh show dev " + nif.getName()).lines().forEach(line -> report.add("  셸: " + line));
        } catch (IOException e) {
            report.add("  셸이 끊김: " + e.getMessage());
        }
    }

    /** UDP 연결은 아무것도 보내지 않고 길이 있는지만 본다. */
    private static String wayTo(Inet6Address address) {
        FileDescriptor socket = null;
        try {
            socket = Os.socket(OsConstants.AF_INET6, OsConstants.SOCK_DGRAM, 0);
            Os.connect(socket, address, 9);
            return "있음";
        } catch (ErrnoException | IOException e) {
            return "없음, " + (e instanceof ErrnoException cause ? OsConstants.errnoName(cause.errno) : e.getMessage());
        } finally {
            if (socket != null) {
                try {
                    Os.close(socket);
                } catch (ErrnoException e) {
                    // 버리는 소켓이다.
                }
            }
        }
    }

    private Inet6Address scoped(byte[] address) {
        try {
            return Inet6Address.getByAddress(null, address, nif.getIndex());
        } catch (java.net.UnknownHostException e) {
            throw new IllegalArgumentException(e);
        }
    }

    private void pause(long ms) {
        long end = System.nanoTime() + ms * 1_000_000;
        while (!closed && System.nanoTime() < end) {
            try {
                Thread.sleep(100);
            } catch (InterruptedException e) {
                return;
            }
        }
    }
}
