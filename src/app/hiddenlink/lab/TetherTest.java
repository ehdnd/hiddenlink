package app.hiddenlink.lab;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;

import java.io.IOException;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.InterfaceAddress;
import java.net.NetworkInterface;
import java.net.Socket;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashSet;
import java.util.List;
import java.util.Set;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;

/**
 * 두 기기 사이에 이미 IP 네트워크가 있을 때 아이폰 앱을 찾아 재 본다. 블루투스 테더링이면 어느 쪽이 나눠 주든 되고,
 * 지금 쓰는 숨김 와이파이로 이어져 있어도 되므로 견주어 볼 수 있다.
 */
@SuppressWarnings("deprecation") // getAllNetworks를 대신하는 콜백으로는 지금 있는 네트워크를 한 번에 볼 수 없다.
final class TetherTest {
    private static final int PORT = 7899; // 아이폰 앱의 LabNetwork
    private static final long MEASURE_MS = 6_000;
    private static final int CONNECT_MS = 1_500;

    private record Place(InetAddress phone, Network network) {
        Socket open(int timeoutMs) throws IOException {
            Socket socket = network == null ? new Socket() : network.getSocketFactory().createSocket();
            try {
                socket.setTcpNoDelay(true);
                socket.connect(new InetSocketAddress(phone, PORT), timeoutMs);
                return socket;
            } catch (IOException e) {
                socket.close();
                throw e;
            }
        }
    }

    private final ConnectivityManager connectivity;
    private final Report report;

    TetherTest(Context context, Report report) {
        connectivity = context.getSystemService(ConnectivityManager.class);
        this.report = report;
    }

    void run() throws IOException, InterruptedException {
        report.title("블루투스 테더링(또는 지금 있는 네트워크)으로 잇기");
        List<Place> places = new ArrayList<>();
        Set<String> upstream = joined(places);
        shared(places, upstream);
        if (places.isEmpty()) {
            throw new IOException("두 기기를 잇는 네트워크가 없음. 화면의 안내대로 블루투스 테더링을 먼저 켜 주세요");
        }
        Place phone = search(places);
        if (phone == null) {
            throw new IOException(places.size() + "곳을 찾아봤지만 아이폰 앱이 없음. 아이폰에서 ‘실험 켜기’가 켜져 있는지, 아이폰이 이 네트워크에 붙었는지 봐 주세요");
        }
        try (Socket socket = phone.open(8_000);
             Meter meter = new Meter(socket.getInputStream(), socket.getOutputStream(), 64 * 1024, socket)) {
            report.add("아이폰 앱을 찾음");
            report.add(meter.all(MEASURE_MS));
        }
    }

    /** 탭이 붙어 있는 네트워크들. 아이폰의 개인용 핫스팟이면 아이폰은 언제나 172.20.10.1이다. */
    private Set<String> joined(List<Place> places) throws IOException {
        Set<String> names = new HashSet<>();
        for (Network network : connectivity.getAllNetworks()) {
            LinkProperties link = connectivity.getLinkProperties(network);
            NetworkCapabilities can = connectivity.getNetworkCapabilities(network);
            if (link == null || can == null) {
                continue;
            }
            StringBuilder line = new StringBuilder("붙어 있는 곳 " + link.getInterfaceName() + ":"
                    + (can.hasTransport(NetworkCapabilities.TRANSPORT_BLUETOOTH) ? " 블루투스" : "")
                    + (can.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ? " 와이파이" : "")
                    + (can.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) ? " 유선" : "")
                    + (can.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) ? " 셀룰러" : "")
                    + (can.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ? " VPN" : "")
                    + (can.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) ? ", 인터넷 됨" : ", 인터넷 확인 안 됨"));
            if (link.getInterfaceName() != null && !can.hasCapability(NetworkCapabilities.NET_CAPABILITY_LOCAL_NETWORK)) {
                names.add(link.getInterfaceName());
            }
            for (LinkAddress address : link.getLinkAddresses()) {
                if (!can.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
                        && String.valueOf(address.getAddress().getHostAddress()).startsWith("172.20.10.")) {
                    line.append(", 아이폰의 개인용 핫스팟");
                    places.add(new Place(InetAddress.getByAddress(new byte[] {(byte) 172, 20, 10, 1}), network));
                }
            }
            report.add(line.toString());
        }
        return names;
    }

    /** 탭이 나눠 주는 네트워크들. 아이폰이 받은 주소는 알 수 없으므로 모두 찾아본다. */
    private void shared(List<Place> places, Set<String> upstream) throws IOException {
        for (NetworkInterface nif : Collections.list(NetworkInterface.getNetworkInterfaces())) {
            if (!nif.isUp() || nif.isLoopback() || nif.isPointToPoint() || upstream.contains(nif.getName())) {
                continue;
            }
            for (InterfaceAddress own : nif.getInterfaceAddresses()) {
                if (!(own.getAddress() instanceof Inet4Address) || !own.getAddress().isSiteLocalAddress()) {
                    continue;
                }
                report.add("탭이 나눠 주는 곳 " + nif.getName() + ": " + own.getAddress().getHostAddress() + "/" + own.getNetworkPrefixLength());
                byte[] address = own.getAddress().getAddress();
                byte last = address[3];
                for (int host = 1; host < 255; host++) {
                    if (host != (last & 0xff)) {
                        address[3] = (byte) host;
                        places.add(new Place(InetAddress.getByAddress(address), null));
                    }
                }
            }
        }
    }

    private Place search(List<Place> places) throws InterruptedException {
        ConcurrentLinkedQueue<Place> found = new ConcurrentLinkedQueue<>();
        for (int round = 0; round < 3 && found.isEmpty(); round++) {
            ExecutorService workers = Executors.newFixedThreadPool(64);
            for (Place place : places) {
                workers.execute(() -> {
                    try (Socket ignored = place.open(CONNECT_MS)) {
                        found.add(place);
                    } catch (IOException e) {
                        // 여기에는 없다.
                    }
                });
            }
            workers.shutdown();
            workers.awaitTermination(30, TimeUnit.SECONDS);
        }
        return found.peek();
    }
}
