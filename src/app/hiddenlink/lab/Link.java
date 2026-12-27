package app.hiddenlink.lab;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.wifi.WifiManager;

import java.io.Closeable;
import java.io.IOException;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.Inet6Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.MulticastSocket;
import java.net.NetworkInterface;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.SocketException;
import java.net.SocketTimeoutException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.BlockingQueue;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;
import java.util.regex.Pattern;

/**
 * 퀵쉐어가 여는 에어드롭의 통로를 기다린다. 생기면 그 위에 이 앱의 이름을 알리고, 그것을 본 아이폰 앱이 들어오면 받는다.
 * 통로에서 이 앱이 먼저 말을 걸 길은 막혀 있지만, 들어온 연결로는 양쪽으로 오간다.
 */
final class Link implements Closeable {
    private static final int PORT = 7897;
    private static final int ANNOUNCE_MS = 500;
    /** 링크 로컬 주소가 있어도 옆 기기와 이어진 것이 아닌 인터페이스. */
    private static final Pattern ORDINARY = Pattern.compile("(lo|dummy|ifb|tun|rmnet|r_rmnet|ccmni|v4-).*");

    private final Report report;
    private final Shell shell; // adb로 시작했을 때만 있다.
    private final ConnectivityManager connectivity;
    private final WifiManager.MulticastLock multicast;
    private final ServerSocket server;
    private final NetworkLog networks = new NetworkLog();
    private final Set<String> ordinary = Collections.synchronizedSet(new HashSet<>()); // 와이파이처럼 인터넷이 되는 네트워크
    private final Map<String, Long> up = new ConcurrentHashMap<>(); // 지금 있는 통로와 처음 본 때
    private final BlockingQueue<Phone> phones = new LinkedBlockingQueue<>();
    private final BlockingQueue<Phone> extras = new LinkedBlockingQueue<>();
    private volatile boolean closed;
    private volatile boolean heardPhone;

    Link(Context context, Report report, Shell shell) throws IOException {
        this.report = report;
        this.shell = shell;
        connectivity = context.getSystemService(ConnectivityManager.class);
        for (Network network : connectivity.getAllNetworks()) { // 콜백은 늦게 오므로 이미 있는 것은 먼저 적어 둔다.
            networks.onLinkPropertiesChanged(network, connectivity.getLinkProperties(network));
        }
        int channel = context.getSystemService(WifiManager.class).getConnectionInfo().getFrequency();
        report.add("시스템이 쓰는 네트워크: " + ordinary + ", 탭의 Wi-Fi " + (channel > 0 ? channel + "MHz에 이어짐" : "이어지지 않음"));
        server = new ServerSocket(PORT);
        connectivity.registerNetworkCallback(new NetworkRequest.Builder().clearCapabilities().build(), networks);
        multicast = context.getSystemService(WifiManager.class).createMulticastLock("lab");
        multicast.acquire();
        spawn("watch", this::watch);
        spawn("accept", this::accept);
    }

    @Override
    public void close() throws IOException {
        closed = true;
        server.close();
        connectivity.unregisterNetworkCallback(networks);
        multicast.release();
        phones.forEach(Phone::close);
        extras.forEach(Phone::close);
    }

    boolean isUp() {
        return !up.isEmpty();
    }

    /** 가장 늦게 생긴 통로의 이름. 없으면 null */
    String newest() {
        return up.entrySet().stream().max(Map.Entry.comparingByValue()).map(Map.Entry::getKey).orElse(null);
    }

    /** 아이폰이 스스로 들어올 때까지 기다린다. 오지 않으면 null */
    Phone next(long ms) throws InterruptedException {
        return phones.poll(ms, TimeUnit.MILLISECONDS);
    }

    /** 더 걸어 달라고 한 연결들. 다 오지 않으면 온 것만 준다. */
    List<Phone> extras(int tag, int count, long ms) throws InterruptedException {
        List<Phone> found = new ArrayList<>();
        long end = System.nanoTime() + ms * 1_000_000;
        while (found.size() < count) {
            Phone phone = extras.poll(Math.max(0, end - System.nanoTime()), TimeUnit.NANOSECONDS);
            if (phone == null) {
                break;
            }
            if (phone.tag == tag) {
                found.add(phone);
            } else {
                phone.close();
            }
        }
        return found;
    }

    /** 아이폰이 들어오지 않을 때 무엇이 모자란지. */
    String whatIsMissing() {
        if (up.isEmpty()) {
            return "에어드롭 통로가 생기지 않았음";
        }
        return heardPhone ? "통로에서 아이폰 앱이 답하지만 들어오지 않음"
                : "통로는 생겼지만 아이폰 앱이 보이지 않음. 아이폰의 실험 화면이 열려 있는지 봐 주세요";
    }

    private void watch() throws InterruptedException {
        while (!closed) {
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
            if (own == null || ORDINARY.matcher(name).matches() || ordinary.contains(name)) {
                continue;
            }
            now.add(name);
            if (up.containsKey(name)) {
                continue;
            }
            int most = nif.getMTU(); // 그새 사라졌으면 예외가 난다.
            up.put(name, System.nanoTime());
            byte[] address = own.getAddress();
            report.add("새 통로 " + name + ": 한 번에 " + most + "바이트, 하드웨어 주소에서 나온 주소 "
                    + (address[11] == (byte) 0xff && address[12] == (byte) 0xfe));
            shell("ip -d -s link show dev " + name + "; ip -6 rule | grep -vE 'lookup (dummy0|wlan0|local|legacy_)'; ip -6 route show table all | grep -w " + name);
            spawn("announce " + name, () -> announce(nif, own));
        }
        for (String name : List.copyOf(up.keySet())) {
            if (!now.contains(name)) {
                report.add("사라진 통로 " + name + ", " + (System.nanoTime() - up.remove(name)) / 1_000_000_000L + "초 동안 있었음");
            }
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

    /** 통로가 사라질 때까지 이름을 알리고, 아이폰 앱이 있는지도 물어본다. */
    private void announce(NetworkInterface nif, Inet6Address own) throws IOException {
        // 아이폰은 이미 아는 이름이 다시 나타나면 새 탭으로 여기지 않으므로 통로마다 이름을 새로 짓는다.
        String id = Long.toString(System.currentTimeMillis() / 100 % 1_000_000);
        byte[] hello = Mdns.announcement(id, own.getAddress(), PORT, Mdns.TABLET_TCP);
        byte[] question = Mdns.question(false, Mdns.PHONE);
        InetSocketAddress group = new InetSocketAddress(Inet6Address.getByAddress(null, Mdns.GROUP, nif.getIndex()), Mdns.PORT);
        try (MulticastSocket socket = new MulticastSocket(null)) {
            socket.setReuseAddress(true);
            socket.bind(new InetSocketAddress(Mdns.PORT));
            socket.setNetworkInterface(nif);
            socket.setTimeToLive(255);
            socket.joinGroup(group, nif);
            while (!closed && up.containsKey(nif.getName())) {
                try {
                    socket.send(new DatagramPacket(question, question.length, group));
                    socket.send(new DatagramPacket(hello, hello.length, group));
                } catch (IOException e) {
                    // 통로가 막 생겼거나 사라지는 중이다. 다음에 다시 보낸다.
                }
                listen(socket, own);
            }
        }
    }

    private void listen(MulticastSocket socket, Inet6Address own) throws IOException {
        DatagramPacket packet = new DatagramPacket(new byte[9000], 9000);
        long end = System.nanoTime() + ANNOUNCE_MS * 1_000_000L;
        for (long left = ANNOUNCE_MS; left > 0; left = (end - System.nanoTime()) / 1_000_000) {
            socket.setSoTimeout((int) left);
            try {
                socket.receive(packet);
            } catch (SocketTimeoutException e) {
                return;
            }
            if (!heardPhone && !own.equals(packet.getAddress())) {
                try {
                    heardPhone = Mdns.read(packet.getData(), packet.getLength()).stream().anyMatch(entry -> entry.isPointer() && entry.name().equals(Mdns.PHONE));
                } catch (IOException e) {
                    // 읽을 수 없는 꾸러미는 버린다.
                }
            }
        }
    }

    private void accept() throws IOException {
        while (true) {
            Socket socket = server.accept();
            spawn("greet", () -> {
                try {
                    Phone phone = new Phone(socket);
                    if (phone.tag == 0) {
                        report.add("아이폰이 들어옴: " + phone.place + ", " + phone.about);
                    }
                    (phone.tag == 0 ? phones : extras).add(phone);
                } catch (IOException e) {
                    socket.close();
                    throw e;
                }
            });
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

    private void spawn(String name, Lab.Step work) {
        Thread thread = new Thread(() -> {
            try {
                work.run();
            } catch (Exception e) {
                if (!closed) {
                    report.add("  " + name + ": " + e.getMessage());
                }
            }
        }, name);
        thread.setDaemon(true);
        thread.start();
    }

    /** 안드로이드가 이 통로를 네트워크로 알고 있으면 여기에 나온다. 이 앱이 그 네트워크를 골라 쓸 수 있는지도 본다. */
    private final class NetworkLog extends ConnectivityManager.NetworkCallback {
        private final Set<String> told = Collections.synchronizedSet(new HashSet<>());

        @Override
        public void onLinkPropertiesChanged(Network network, LinkProperties link) {
            NetworkCapabilities can = connectivity.getNetworkCapabilities(network);
            String name = link == null ? null : link.getInterfaceName();
            if (name == null || can == null) {
                return;
            }
            if (can.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) {
                ordinary.add(name);
            } else if (told.add(name)) {
                report.add("시스템이 네트워크로 등록함: " + name + ", " + can + ", 길 " + link.getRoutes());
                String result = "됨";
                try (DatagramSocket socket = new DatagramSocket()) {
                    network.bindSocket(socket);
                } catch (IOException e) {
                    result = "안 됨, " + e.getMessage();
                }
                report.add("  이 앱이 그 네트워크를 골라 쓰기: " + result);
            }
        }
    }
}
