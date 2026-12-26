package app.hiddenlink.tab;

import android.content.Context;
import android.net.Network;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.util.Log;

import java.net.InetAddress;
import java.net.NetworkInterface;
import java.net.SocketException;
import java.util.HashSet;
import java.util.List;
import java.util.Set;
import java.util.concurrent.Executor;
import java.util.function.IntConsumer;

/** 이 탭의 무선 디버깅이 연 포트를 찾는다. 포트는 켤 때마다 바뀌고 mDNS로만 알려진다. Android 16 이상에서 쓴다. */
final class OwnAdb implements NsdManager.DiscoveryListener {
    /** '페어링 코드로 기기 페어링' 창이 떠 있는 동안 있는 서비스. */
    static final String PAIRING = "_adb-tls-pairing._tcp";
    /** 무선 디버깅이 켜져 있는 동안 있는 서비스. */
    static final String CONNECT = "_adb-tls-connect._tcp";

    private static final String TAG = "HiddenLink";

    private final NsdManager nsd;
    private final Executor executor;
    private final IntConsumer onPort;
    private final Set<NsdManager.ServiceInfoCallback> watching = new HashSet<>();
    private int lastPort;
    private boolean closed;

    /** @param onPort 포트를 찾거나 바뀔 때마다 executor에서 불린다. 이미 닫힌 예전 포트가 먼저 올 수도 있다. */
    OwnAdb(Context context, String type, Executor executor, IntConsumer onPort) {
        this.nsd = context.getSystemService(NsdManager.class);
        this.executor = executor;
        this.onPort = onPort;
        nsd.discoverServices(type, NsdManager.PROTOCOL_DNS_SD, (Network) null, executor, this);
    }

    /** executor에서 부른다. */
    void close() {
        if (closed) {
            return;
        }
        closed = true;
        nsd.stopServiceDiscovery(this);
        watching.forEach(nsd::unregisterServiceInfoCallback);
        watching.clear();
    }

    @Override
    public void onServiceFound(NsdServiceInfo service) {
        if (closed) {
            return;
        }
        NsdManager.ServiceInfoCallback callback = new NsdManager.ServiceInfoCallback() {
            @Override
            public void onServiceUpdated(NsdServiceInfo info) {
                if (!closed && info.getPort() != lastPort && isThisDevice(info.getHostAddresses())) {
                    lastPort = info.getPort();
                    onPort.accept(lastPort);
                }
            }

            @Override
            public void onServiceLost() {
            }

            @Override
            public void onServiceInfoCallbackRegistrationFailed(int error) {
                Log.w(TAG, "무선 디버깅 주소를 읽지 못함: " + error);
                watching.remove(this);
            }

            @Override
            public void onServiceInfoCallbackUnregistered() {
            }
        };
        watching.add(callback);
        nsd.registerServiceInfoCallback(service, executor, callback);
    }

    /** 같은 Wi-Fi에 있는 다른 기기의 무선 디버깅은 무시한다. */
    private static boolean isThisDevice(List<InetAddress> addresses) {
        for (InetAddress address : addresses) {
            try {
                if (NetworkInterface.getByInetAddress(address) != null) {
                    return true;
                }
            } catch (SocketException e) {
                Log.w(TAG, "주소를 확인하지 못함", e);
            }
        }
        return false;
    }

    @Override
    public void onServiceLost(NsdServiceInfo service) {
    }

    @Override
    public void onDiscoveryStarted(String type) {
    }

    @Override
    public void onDiscoveryStopped(String type) {
    }

    @Override
    public void onStartDiscoveryFailed(String type, int error) {
        Log.w(TAG, "무선 디버깅을 찾지 못함: " + error);
        closed = true;
    }

    @Override
    public void onStopDiscoveryFailed(String type, int error) {
    }
}
