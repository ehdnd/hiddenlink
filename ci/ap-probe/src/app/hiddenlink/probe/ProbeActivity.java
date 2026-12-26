package app.hiddenlink.probe;

import android.app.Activity;
import android.net.wifi.SoftApConfiguration;
import android.net.wifi.WifiManager;
import android.net.wifi.WifiSsid;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;

import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.nio.charset.StandardCharsets;
import java.util.Collections;
import java.util.concurrent.Executor;

/**
 * 서명·루트·Shizuku 권한이 없는 일반 앱이 이름을 숨긴 액세스 포인트를 켤 수 있는지 확인한다.
 * 인텐트 extra: route = system | public | tether, band = 1(2.4 GHz) | 2(5 GHz),
 * hidden = true | false, delay = 밀리초.
 */
public class ProbeActivity extends Activity {
    private static final String TAG = "HLPROBE";
    private static final int CLEANUP_MS = 2_000;
    private static WifiManager.LocalOnlyHotspotReservation reservation; // 앱을 다시 띄우지 않고 이어서 시험한다.

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        int delay = getIntent().getIntExtra("delay", 0);
        if (reservation != null) {
            reservation.close();
            reservation = null;
            delay = Math.max(delay, CLEANUP_MS);
        }
        new Handler(Looper.getMainLooper()).postDelayed(this::probe, delay);
    }

    private void probe() {
        String route = getIntent().getStringExtra("route");
        int band = getIntent().getIntExtra("band", 1);
        boolean hidden = getIntent().getBooleanExtra("hidden", true);
        String method = "public".equals(route)
                ? "startLocalOnlyHotspotWithConfiguration" : "startLocalOnlyHotspot";
        Log.i(TAG, "BEGIN sdk=" + Build.VERSION.SDK_INT + " method=" + method + " band=" + band
                + " hidden=" + hidden);
        try {
            SoftApConfiguration config = buildConfig(band, hidden);
            if (route.equals("tether")) {
                TetherRoute.start(this, config);
                return;
            }
            Log.i(TAG, "BUILT hidden=" + config.isHiddenSsid() + " " + config);
            Method start = WifiManager.class.getMethod(method, SoftApConfiguration.class,
                    Executor.class, WifiManager.LocalOnlyHotspotCallback.class);
            start.invoke(getSystemService(WifiManager.class), config, getMainExecutor(), callback());
            Log.i(TAG, "CALLED");
        } catch (InvocationTargetException e) {
            Log.e(TAG, "REFUSED " + e.getCause(), e.getCause());
        } catch (ReflectiveOperationException | RuntimeException e) {
            Log.e(TAG, "BLOCKED " + e, e);
        }
    }

    static SoftApConfiguration buildConfig(int band, boolean hidden)
            throws ReflectiveOperationException {
        Class<?> type = Class.forName("android.net.wifi.SoftApConfiguration$Builder");
        Object builder = type.getConstructor().newInstance();
        type.getMethod("setWifiSsid", WifiSsid.class).invoke(builder,
                WifiSsid.fromBytes("hl-probe".getBytes(StandardCharsets.UTF_8)));
        type.getMethod("setPassphrase", String.class, int.class).invoke(builder, "probe-pass-1234",
                SoftApConfiguration.SECURITY_TYPE_WPA2_PSK);
        type.getMethod("setHiddenSsid", boolean.class).invoke(builder, hidden);
        type.getMethod("setAutoShutdownEnabled", boolean.class).invoke(builder, false);
        type.getMethod("setBand", int.class).invoke(builder, band);
        return (SoftApConfiguration) type.getMethod("build").invoke(builder);
    }

    private WifiManager.LocalOnlyHotspotCallback callback() {
        return new WifiManager.LocalOnlyHotspotCallback() {
            @Override
            public void onStarted(WifiManager.LocalOnlyHotspotReservation started) {
                reservation = started;
                SoftApConfiguration running = started.getSoftApConfiguration();
                Log.i(TAG, "STARTED hidden=" + running.isHiddenSsid() + " " + running);
                logAddresses();
            }

            @Override
            public void onStopped() {
                Log.i(TAG, "STOPPED");
            }

            @Override
            public void onFailed(int reason) {
                Log.e(TAG, "FAILED reason=" + reason);
            }
        };
    }

    private static void logAddresses() {
        try {
            for (NetworkInterface nif : Collections.list(NetworkInterface.getNetworkInterfaces())) {
                for (InetAddress address : Collections.list(nif.getInetAddresses())) {
                    if (address.isSiteLocalAddress()) {
                        Log.i(TAG, "IFACE " + nif.getName() + " " + address.getHostAddress());
                    }
                }
            }
        } catch (java.net.SocketException e) {
            Log.e(TAG, "interfaces", e);
        }
    }
}
