package app.hiddenlink.lab;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.wifi.WifiManager;

import java.io.IOException;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.Inet6Address;
import java.net.InetSocketAddress;
import java.net.NetworkInterface;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.SocketException;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.atomic.AtomicLong;

/**
 * 퀵쉐어가 아이폰과 파일을 주고받는 동안 탭에는 애플 기기끼리 쓰는 무선 통로가 생긴다. 이름이 없는 통로라 와이파이 목록에
 * 나오지 않는다. 이 앱도 그 통로를 쓸 수 있는지, 그 너머에서 아이폰 앱이 답하는지, 통로가 얼마나 남아 있는지 본다.
 */
final class AirDropTest {
    static final int PORT = 7897;
    /** 파일을 보내는 동안과, 보내기를 끝낸 뒤 통로가 사라지는지 보는 동안. */
    private static final int SEND_SECONDS = 150;
    private static final int AFTER_SECONDS = 60;

    private final Context context;
    private final Report report;
    private final Shell shell; // adb로 시작했을 때만 있다.
    private final Map<String, LinkProbe> probes = new HashMap<>();
    private final Map<String, Long> seen = new HashMap<>();
    private final AtomicLong datagrams = new AtomicLong();
    private long started;

    AirDropTest(Context context, Report report, Shell shell) {
        this.context = context;
        this.report = report;
        this.shell = shell;
    }

    void run() throws IOException, InterruptedException {
        report.title("에어드롭 통로");
        ConnectivityManager connectivity = context.getSystemService(ConnectivityManager.class);
        ConnectivityManager.NetworkCallback networks = new NetworkLog(connectivity);
        WifiManager.MulticastLock multicast = context.getSystemService(WifiManager.class).createMulticastLock("lab");
        try (ServerSocket tcp = new ServerSocket(PORT); DatagramSocket udp = new DatagramSocket(PORT)) {
            multicast.acquire();
            connectivity.registerNetworkCallback(new NetworkRequest.Builder().clearCapabilities().build(), networks);
            spawn("incoming", () -> accept(tcp));
            spawn("datagrams", () -> count(udp));
            started = System.nanoTime();
            for (NetworkInterface nif : Collections.list(NetworkInterface.getNetworkInterfaces())) {
                seen.put(nif.getName(), 0L);
            }
            report.add("처음 있던 인터페이스: " + String.join(" ", new java.util.TreeSet<>(seen.keySet())));
            shell("service list | grep -iE 'mosey|awdl'; getprop | grep -iE 'mosey|awdl'; ip -6 rule");
            SlowFile.begin();
            watch(SEND_SECONDS);
            SlowFile.end();
            report.add("파일 보내기를 멈춤, 읽어 간 양 " + SlowFile.read() / 1024 + "KB. 통로가 언제 사라지는지 봄");
            watch(AFTER_SECONDS);
        } finally {
            SlowFile.end();
            connectivity.unregisterNetworkCallback(networks);
            multicast.release();
            probes.values().forEach(LinkProbe::close);
        }
        for (LinkProbe probe : probes.values()) {
            report.add(probe.summary());
        }
        report.add("아이폰이 보낸 UDP " + datagrams.get() / 1024 + "KB를 받음");
        if (probes.isEmpty()) {
            throw new IOException("새 통로가 하나도 생기지 않았음");
        }
    }

    private void watch(int seconds) throws IOException, InterruptedException {
        long end = System.nanoTime() + seconds * 1_000_000_000L;
        while (System.nanoTime() < end) {
            Set<String> now = new HashSet<>();
            for (NetworkInterface nif : Collections.list(NetworkInterface.getNetworkInterfaces())) {
                now.add(nif.getName());
                look(nif);
            }
            for (Map.Entry<String, Long> old : seen.entrySet()) {
                if (old.getValue() > 0 && !now.contains(old.getKey())) {
                    report.add("사라진 통로 " + old.getKey() + ", " + (System.nanoTime() - old.getValue()) / 1_000_000_000L + "초 동안 있었음");
                    old.setValue(-1L);
                    LinkProbe probe = probes.get(old.getKey());
                    if (probe != null) {
                        probe.close();
                    }
                }
            }
            Thread.sleep(250);
        }
    }

    /** 새로 생긴 인터페이스를 살핀다. 처음부터 있던 것은 건드리지 않는다. */
    private void look(NetworkInterface nif) throws SocketException {
        String name = nif.getName();
        Long since = seen.get(name);
        if (since == null || since < 0) {
            seen.put(name, System.nanoTime());
            report.add("새 통로 " + name + ": 한 번에 " + nif.getMTU() + "바이트, 여럿에게 보내기 " + nif.supportsMulticast());
            LinkProbe old = probes.remove(name);
            if (old != null) {
                report.add(old.summary());
            }
        } else if (since == 0) {
            return;
        }
        if (probes.containsKey(name)) {
            return;
        }
        for (var address : Collections.list(nif.getInetAddresses())) {
            if (address instanceof Inet6Address own && own.isLinkLocalAddress()) {
                shell("ip -o link show dev " + name + "; ip -6 rule | grep -vE 'lookup (dummy0|wlan0|local|legacy_)'; ip -6 route show table all | grep -w " + name);
                LinkProbe probe = new LinkProbe(nif, own, report, shell);
                probes.put(name, probe);
                probe.start();
                return;
            }
        }
    }

    private void shell(String script) {
        if (shell == null) {
            return;
        }
        try {
            shell.run(script).lines().forEach(line -> report.add("  셸: " + line));
        } catch (IOException e) {
            report.add("  셸이 끊김: " + e.getMessage());
        }
    }

    /** 아이폰이 탭을 찾아 들어오는 쪽. */
    private void accept(ServerSocket server) throws IOException {
        while (true) {
            Socket socket = server.accept();
            report.add("아이폰이 탭으로 들어옴: " + place(socket));
            spawn("incoming", () -> {
                try (socket; Meter meter = new Meter(socket.getInputStream(), socket.getOutputStream(), 64 * 1024, socket)) {
                    socket.setTcpNoDelay(true);
                    report.add("  아이폰 → 탭 연결: " + meter.all(4_000));
                }
            });
        }
    }

    private void count(DatagramSocket udp) throws IOException {
        DatagramPacket packet = new DatagramPacket(new byte[2048], 2048);
        while (true) {
            udp.receive(packet);
            if (datagrams.getAndAdd(packet.getLength()) == 0) {
                report.add("아이폰이 보낸 UDP가 들어오기 시작함");
            }
        }
    }

    private static String place(Socket socket) {
        return socket.getLocalAddress() instanceof Inet6Address address && address.getScopedInterface() != null
                ? address.getScopedInterface().getName() : "이름 없는 곳";
    }

    private void spawn(String name, Lab.Step work) {
        Thread thread = new Thread(() -> {
            try {
                work.run();
            } catch (SocketException e) {
                // 시험이 끝나 소켓이 닫혔다.
            } catch (Exception e) {
                report.add("  " + name + ": " + e.getMessage());
            }
        }, name);
        thread.setDaemon(true);
        thread.start();
    }

    /** 안드로이드가 이 통로를 네트워크로 알고 있으면 여기에 나온다. */
    private final class NetworkLog extends ConnectivityManager.NetworkCallback {
        private final ConnectivityManager connectivity;
        private final Set<String> told = Collections.synchronizedSet(new HashSet<>());

        NetworkLog(ConnectivityManager connectivity) {
            this.connectivity = connectivity;
        }

        @Override
        public void onLinkPropertiesChanged(Network network, LinkProperties link) {
            NetworkCapabilities can = connectivity.getNetworkCapabilities(network);
            if (link.getInterfaceName() != null && told.add(link.getInterfaceName()) && System.nanoTime() - started > 1_000_000_000L) {
                report.add("시스템이 네트워크로 등록함: " + link.getInterfaceName() + ", "
                        + (can == null ? "" : can.toString().replaceAll("SSID: \"[^\"]*\"", "SSID: (이름)")));
            }
        }
    }
}
