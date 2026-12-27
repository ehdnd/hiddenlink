package app.hiddenlink.lab;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;

import java.io.IOException;
import java.net.Inet4Address;
import java.net.InetSocketAddress;
import java.net.Socket;

/** 아이폰의 개인용 핫스팟에 블루투스(또는 USB)로 붙어 있을 때, 그 길로 아이폰 앱에 닿는지 보고 재 본다. */
final class TetherTest {
    static final int PORT = 7899; // 아이폰 앱의 LabNetwork
    private static final String PHONE = "172.20.10.1"; // 어느 아이폰에서나 같다.
    private static final long MEASURE_MS = 6_000;

    private final ConnectivityManager connectivity;
    private final Report report;

    TetherTest(Context context, Report report) {
        connectivity = context.getSystemService(ConnectivityManager.class);
        this.report = report;
    }

    void run() throws IOException {
        report.title("아이폰의 개인용 핫스팟으로 잇기");
        Network hotspot = find();
        if (hotspot == null) {
            throw new IOException("아이폰의 핫스팟(172.20.10.x)에 붙어 있지 않음. 화면의 안내대로 블루투스로 먼저 연결해 주세요");
        }
        try (Socket socket = hotspot.getSocketFactory().createSocket()) {
            socket.setTcpNoDelay(true);
            socket.connect(new InetSocketAddress(PHONE, PORT), 8_000);
            report.add("아이폰 앱에 닿음");
            try (Meter meter = new Meter(socket.getInputStream(), socket.getOutputStream(), 64 * 1024, socket)) {
                report.add(meter.all(MEASURE_MS));
            }
        }
    }

    @SuppressWarnings("deprecation")
    private Network find() {
        Network found = null;
        for (Network network : connectivity.getAllNetworks()) {
            LinkProperties link = connectivity.getLinkProperties(network);
            NetworkCapabilities can = connectivity.getNetworkCapabilities(network);
            if (link == null || can == null) {
                continue;
            }
            StringBuilder line = new StringBuilder("연결 " + link.getInterfaceName() + ":"
                    + (can.hasTransport(NetworkCapabilities.TRANSPORT_BLUETOOTH) ? " 블루투스" : "")
                    + (can.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ? " 와이파이" : "")
                    + (can.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) ? " 유선" : "")
                    + (can.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) ? " 셀룰러" : "")
                    + (can.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ? " VPN" : "")
                    + (can.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) ? ", 인터넷 됨" : ", 인터넷 확인 안 됨"));
            for (LinkAddress address : link.getLinkAddresses()) {
                if (address.getAddress() instanceof Inet4Address && address.getAddress().getHostAddress().startsWith("172.20.10.")) {
                    line.append(", 아이폰의 핫스팟 (").append(link.getMtu()).append(')');
                    if (!can.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
                        found = network;
                    }
                }
            }
            report.add(line.toString());
        }
        return found;
    }
}
