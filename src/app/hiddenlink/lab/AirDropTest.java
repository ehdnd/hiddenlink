package app.hiddenlink.lab;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothManager;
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
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.SocketException;
import java.net.SocketTimeoutException;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.function.BooleanSupplier;
import java.util.regex.Pattern;

/**
 * 퀵쉐어가 아이폰과 파일을 주고받는 동안 탭에는 애플 기기끼리 쓰는 무선 통로가 생긴다. 이름이 없는 통로라 와이파이 목록에
 * 나오지 않는다. 이 앱도 그 통로를 쓸 수 있는지, 그 너머에서 아이폰 앱이 답하는지, 통로가 얼마나 남아 있는지 본다.
 */
final class AirDropTest {
    static final int PORT = 7897;
    /** 공유 창을 띄우기 전에 받기 모드만으로도 통로가 있는지 보는 동안, 파일을 보내는 동안, 보내기를 끝낸 뒤 통로가 사라지는지 보는 동안. */
    private static final int BEFORE_SECONDS = 15;
    private static final int SEND_SECONDS = 150;
    private static final int AFTER_SECONDS = 60;
    /** 파일을 읽기 시작하고 이만큼 지나도 아이폰의 답이 없으면 빨리 읽게 한다. */
    private static final int PATIENCE_SECONDS = 30;

    /** 링크 로컬 주소가 있어도 옆 기기와 이어진 것이 아닌 인터페이스. */
    private static final Pattern ORDINARY = Pattern.compile("(lo|dummy|ifb|tun|rmnet|r_rmnet|ccmni|v4-).*");

    private final Context context;
    private final Report report;
    private final Shell shell; // adb로 시작했을 때만 있다.
    private final Map<String, LinkProbe> probes = new HashMap<>();
    private final Map<String, Long> seen = new HashMap<>(); // 지금 있는 통로와 처음 본 때
    private final Set<String> known = Collections.synchronizedSet(new HashSet<>()); // 와이파이처럼 시스템이 쓰는 네트워크
    private int gone;
    private final Flood flood = new Flood();
    private volatile long started;

    AirDropTest(Context context, Report report, Shell shell) {
        this.context = context;
        this.report = report;
        this.shell = shell;
    }

    void run() throws IOException, InterruptedException {
        report.title("에어드롭 통로");
        ConnectivityManager connectivity = context.getSystemService(ConnectivityManager.class);
        String obstacle = obstacle(connectivity);
        if (obstacle != null) {
            throw new IOException(obstacle);
        }
        NetworkLog networks = new NetworkLog(connectivity);
        WifiManager.MulticastLock multicast = context.getSystemService(WifiManager.class).createMulticastLock("lab");
        shell("service list | grep -iE 'mosey|awdl'; getprop | grep -iE 'mosey|awdl'; ip -6 rule");
        for (Network network : connectivity.getAllNetworks()) { // 콜백은 늦게 오므로 이미 있는 것은 먼저 적어 둔다.
            networks.onLinkPropertiesChanged(network, connectivity.getLinkProperties(network));
        }
        report.add("시스템이 쓰는 네트워크: " + known);
        connectivity.registerNetworkCallback(new NetworkRequest.Builder().clearCapabilities().build(), networks);
        multicast.acquire();
        SlowFile.begin();
        try (ServerSocket tcp = new ServerSocket(PORT); DatagramSocket udp = new DatagramSocket(PORT)) {
            spawn("incoming", () -> accept(tcp));
            spawn("datagrams", () -> count(udp));
            started = System.nanoTime();
            report.add(BEFORE_SECONDS + "초 동안 그냥 둠. 그다음 공유 창이 뜹니다");
            watch(BEFORE_SECONDS, () -> false);
            context.startActivity(SlowFile.share());
            report.add("공유 창을 띄움. Quick Share를 눌러 아이폰을 고르세요");
            long shared = System.nanoTime();
            watch(PATIENCE_SECONDS, () -> SlowFile.read() == 0 && System.nanoTime() - shared < SEND_SECONDS * 1_000_000_000L);
            if (probes.values().stream().noneMatch(LinkProbe::hasPhone)) {
                report.add("파일을 " + SlowFile.read() / 1024 + "KB 읽어 갔지만 통로에서 아이폰이 답하지 않음. 남은 것은 빨리 읽게 함");
                SlowFile.hurry();
            }
            watch(SEND_SECONDS - PATIENCE_SECONDS, () -> false);
            SlowFile.end();
            report.add("파일 보내기를 멈춤, 읽어 간 양 " + SlowFile.read() / 1024 + "KB. 통로가 언제 사라지는지 봄");
            watch(AFTER_SECONDS, () -> false);
        } finally {
            SlowFile.end();
            probes.values().forEach(LinkProbe::close);
            multicast.release();
            connectivity.unregisterNetworkCallback(networks);
        }
        probes.values().forEach(probe -> report.add(probe.summary()));
        tell(flood.finish());
        if (seen.isEmpty() && gone == 0) {
            throw new IOException("에어드롭 통로가 한 번도 생기지 않았음");
        }
    }

    /** 시작하기 전에 고쳐야 하는 것. 없으면 null */
    private String obstacle(ConnectivityManager connectivity) {
        BluetoothAdapter bluetooth = context.getSystemService(BluetoothManager.class).getAdapter();
        if (!context.getSystemService(WifiManager.class).isWifiEnabled() || bluetooth == null || !bluetooth.isEnabled()) {
            return "탭의 Wi-Fi와 블루투스를 켜고 다시 눌러 주세요";
        }
        for (Network network : connectivity.getAllNetworks()) {
            NetworkCapabilities can = connectivity.getNetworkCapabilities(network);
            if (can != null && can.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
                return "탭에서 히든링크나 다른 VPN의 연결을 끊고 다시 눌러 주세요";
            }
        }
        return null;
    }

    /** @param notYet 이것이 참인 동안은 시간을 세지 않는다. */
    private void watch(int seconds, BooleanSupplier notYet) throws InterruptedException {
        long end = 0;
        while (end == 0 || System.nanoTime() < end) {
            if (end == 0 && !notYet.getAsBoolean()) {
                end = System.nanoTime() + seconds * 1_000_000_000L;
            }
            try {
                look();
            } catch (SocketException e) {
                // 살펴보는 사이에 사라졌다. 다음에 다시 본다.
            }
            Thread.sleep(250);
        }
    }

    private void look() throws SocketException {
        Set<String> now = new HashSet<>();
        for (NetworkInterface nif : Collections.list(NetworkInterface.getNetworkInterfaces())) {
            String name = nif.getName();
            Inet6Address own = linkLocal(nif);
            if (own == null || ORDINARY.matcher(name).matches() || known.contains(name)) {
                continue;
            }
            now.add(name);
            if (seen.containsKey(name)) {
                continue;
            }
            String abilities = "한 번에 " + nif.getMTU() + "바이트, 여럿에게 보내기 " + nif.supportsMulticast(); // 그새 사라졌으면 예외가 난다.
            seen.put(name, System.nanoTime());
            report.add((System.nanoTime() - started < 1_000_000_000L ? "처음부터 있던 통로 " : "새 통로 ") + name + ": " + abilities);
            shell("ip -o link show dev " + name + "; ip -6 rule | grep -vE 'lookup (dummy0|wlan0|local|legacy_)'; ip -6 route show table all | grep -w " + name);
            LinkProbe probe = new LinkProbe(nif, own, report, shell);
            probes.put(name, probe);
            probe.start();
        }
        for (String name : List.copyOf(seen.keySet())) {
            if (!now.contains(name)) {
                boolean ordinary = known.contains(name); // 시험하는 사이에 탭이 와이파이에 붙었다.
                report.add((ordinary ? "보통 네트워크여서 그만 봄 " : "사라진 통로 ") + name + ", "
                        + (System.nanoTime() - seen.remove(name)) / 1_000_000_000L + "초 동안 있었음");
                LinkProbe probe = probes.remove(name);
                probe.close();
                report.add(probe.summary());
                gone += ordinary ? 0 : 1;
            }
        }
        if (probes.values().stream().anyMatch(LinkProbe::hasPhone)) {
            SlowFile.slow(); // 아이폰과 이어졌으니 파일이 천천히 가는 동안 통로를 붙들어 둔다.
        }
    }

    private static Inet6Address linkLocal(NetworkInterface nif) {
        for (InetAddress address : Collections.list(nif.getInetAddresses())) {
            if (address instanceof Inet6Address own && own.isLinkLocalAddress()) {
                return own;
            }
        }
        return null;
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
                    report.add("  아이폰 → 탭 연결: " + LinkProbe.alone(() -> meter.all(4_000)));
                } catch (IOException e) {
                    report.add("  아이폰 → 탭 연결을 재다 끊김: " + e.getMessage());
                }
            });
        }
    }

    private void count(DatagramSocket udp) throws IOException {
        udp.setReceiveBufferSize(4 << 20);
        udp.setSoTimeout(3_000);
        DatagramPacket packet = new DatagramPacket(new byte[2048], 2048);
        while (true) {
            try {
                udp.receive(packet);
                tell(flood.add(packet.getData(), packet.getLength()));
            } catch (SocketTimeoutException e) {
                tell(flood.finish());
            }
        }
    }

    private void tell(String line) {
        if (line != null) {
            report.add(line);
        }
    }

    /** 연결이 어느 통로로 들어왔는지. 와이파이로 들어온 것을 에어드롭으로 여기지 않으려면 알아야 한다. */
    private static String place(Socket socket) throws SocketException {
        NetworkInterface nif = NetworkInterface.getByInetAddress(socket.getLocalAddress());
        return nif == null ? "이름 없는 곳" : nif.getName();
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
            String name = link == null ? null : link.getInterfaceName();
            if (name == null || can == null) {
                return;
            }
            if (can.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) { // 에어드롭의 통로를 네트워크로 등록했다면 이것이 없다.
                known.add(name);
            }
            if (told.add(name) && started > 0) {
                report.add("시스템이 네트워크로 등록함: " + name + ", " + can);
            }
        }
    }
}
