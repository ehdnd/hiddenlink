package app.hiddenlink.tab;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.os.Handler;
import android.os.Looper;

import java.util.HashSet;
import java.util.Set;
import java.util.function.Consumer;

/** 탭이 Wi-Fi에 붙거나 끊길 때마다, 지금 붙어 있는 Wi-Fi가 있는지 메인 스레드에서 알려 준다. */
final class WifiWatch extends ConnectivityManager.NetworkCallback implements AutoCloseable {
    private final ConnectivityManager connectivity;
    private final Consumer<Boolean> onChange;
    private final Set<Network> connected = new HashSet<>(); // 다른 Wi-Fi로 옮겨 가는 동안에는 둘일 수 있다.

    WifiWatch(Context context, Consumer<Boolean> onChange) {
        connectivity = context.getSystemService(ConnectivityManager.class);
        this.onChange = onChange;
        connectivity.registerNetworkCallback(new NetworkRequest.Builder()
                        .addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build(),
                this, new Handler(Looper.getMainLooper()));
    }

    @Override
    public void onAvailable(Network network) {
        connected.add(network);
        onChange.accept(true);
    }

    @Override
    public void onLost(Network network) {
        connected.remove(network);
        onChange.accept(!connected.isEmpty());
    }

    @Override
    public void close() {
        connectivity.unregisterNetworkCallback(this);
    }
}
