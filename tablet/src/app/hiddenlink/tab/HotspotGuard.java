package app.hiddenlink.tab;

import android.content.pm.PackageManager;
import android.net.ConnectivityManager;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.VpnService;
import android.os.Handler;
import android.os.Looper;
import android.os.ParcelFileDescriptor;
import android.util.Log;

import java.io.IOException;
import java.util.HashMap;
import java.util.Map;

/**
 * 탭이 아이폰 핫스팟에 붙어 있는 동안 이 앱만 빼고 모두의 인터넷을 막는다. 권한을 받으려고 잠깐 붙은 사이에도 Wi-Fi를
 * 기다리던 백업 같은 것이 아이폰의 데이터를 쓰고, 그 양이 탭의 Wi-Fi 사용량에 남는다.
 *
 * 모두의 통신을 가져가는 VPN을 열어 두고 아무것도 읽지 않는다. VPN이 열리면 시스템은 앱들이 이미 맺은 연결도 끊는다. 집
 * 공유기 같은 다른 Wi-Fi에서는 막지 않는다. 메인 스레드에서 쓴다.
 */
final class HotspotGuard extends ConnectivityManager.NetworkCallback implements AutoCloseable {
    private static final String TAG = "HiddenLink";
    // 문서에만 쓰는 주소라 어디에도 없다.
    private static final String ADDRESS = "192.0.2.1";
    private static final String DNS = "192.0.2.2";

    private final VpnService service;
    private final ConnectivityManager connectivity;
    private final Map<Network, Boolean> wifis = new HashMap<>(); // 붙어 있는 Wi-Fi마다, 아이폰 핫스팟인가
    private ParcelFileDescriptor vpn;

    HotspotGuard(VpnService service) {
        this.service = service;
        connectivity = service.getSystemService(ConnectivityManager.class);
        connectivity.registerNetworkCallback(new NetworkRequest.Builder()
                        .addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build(),
                this, new Handler(Looper.getMainLooper()));
    }

    /** 붙었을 때에도 불린다. 아이폰인지 알 수 있는 IPv4 주소가 나중에 올 수도 있다. */
    @Override
    public void onLinkPropertiesChanged(Network network, LinkProperties link) {
        wifis.put(network, TabNetworks.isIphoneHotspot(link));
        update();
    }

    @Override
    public void onLost(Network network) {
        wifis.remove(network);
        update();
    }

    @Override
    public void close() {
        connectivity.unregisterNetworkCallback(this);
        unblock();
    }

    private void update() {
        if (wifis.isEmpty() || wifis.containsValue(false)) {
            unblock();
        } else if (vpn == null) {
            block();
        }
    }

    private void block() {
        // 이미 연결해 둔 VPN이 있으면 그대로 둔다. 이 앱의 것이면 여기서 또 열 때 꺼지고, 다른 앱의 것이면 prepare를 부를 때
        // 꺼진다.
        if (StatusHub.current().running() || TabNetworks.isOtherVpnOn(connectivity)) {
            return;
        }
        try {
            if (VpnService.prepare(service) == null) {
                // 바깥 네트워크를 정하지 않아야 설정 앱이 탭을 Wi-Fi에 붙어 있는 것으로 보고 무선 디버깅을 켜 준다.
                vpn = service.new Builder()
                        .setSession(service.getString(R.string.app_name))
                        .addAddress(ADDRESS, 32)
                        .addRoute("0.0.0.0", 0)
                        .addDnsServer(DNS)
                        .addDisallowedApplication(service.getPackageName())
                        .establish();
            }
            Log.i(TAG, vpn == null ? "다른 앱의 인터넷을 막지 못함" : "다른 앱의 인터넷을 막음");
        } catch (PackageManager.NameNotFoundException | RuntimeException e) {
            Log.w(TAG, "다른 앱의 인터넷을 막지 못함", e); // 권한을 받는 데는 지장이 없다.
        }
    }

    private void unblock() {
        if (vpn == null) {
            return;
        }
        try {
            vpn.close();
        } catch (IOException e) {
            Log.w(TAG, "VPN을 닫지 못함", e);
        }
        vpn = null;
        Log.i(TAG, "다른 앱의 인터넷을 풀어 줌");
    }
}
