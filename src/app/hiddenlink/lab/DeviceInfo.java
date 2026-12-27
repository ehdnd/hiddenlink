package app.hiddenlink.lab;

import android.annotation.SuppressLint;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothManager;
import android.content.Context;
import android.content.pm.FeatureInfo;
import android.content.pm.PackageManager;
import android.net.wifi.WifiManager;
import android.net.wifi.aware.WifiAwareManager;
import android.os.Build;

import java.io.IOException;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Set;
import java.util.TreeSet;
import java.util.concurrent.Executor;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;

/** 이 탭이 무엇을 할 수 있는지. 일련번호나 주소처럼 사람을 알아볼 수 있는 것은 적지 않는다. */
final class DeviceInfo {
    private static final String[] APPS = {
            "com.google.android.gms", "com.samsung.android.app.sharelive", "com.samsung.android.aware.service",
            "com.samsung.android.mdx.quickboard", "com.google.android.mosey"};
    /** 자동으로 잇거나 신호를 약하게 하려면 adb 셸에게서 빌려야 하는 권한. */
    private static final String[] BORROWED = {
            "BLUETOOTH_PRIVILEGED", "TETHER_PRIVILEGED", "NETWORK_SETTINGS", "WIFI_UPDATE_COEX_UNSAFE_CHANNELS"};

    // WifiScanner와 WifiAvailableChannel에 있는 값
    private static final int WIFI_BAND_5_GHZ_WITH_DFS = 6;
    private static final int WIFI_BAND_6_GHZ = 8;
    private static final int OP_MODE_SAP = 2;
    // SoftApConfiguration에 있는 값
    private static final int BAND_5GHZ = 2;
    private static final int BAND_6GHZ = 4;

    private DeviceInfo() {
    }

    static void write(Context context, Report report) {
        report.title("이 탭");
        report.add(Build.MODEL + ", 칩 " + Build.SOC_MODEL
                + ", Android " + Build.VERSION.RELEASE + " (API " + Build.VERSION.SDK_INT + "), One UI "
                + property("ro.build.version.oneui") + ", 보안 패치 " + Build.VERSION.SECURITY_PATCH);
        PackageManager packages = context.getPackageManager();
        Set<String> features = new TreeSet<>();
        for (FeatureInfo feature : packages.getSystemAvailableFeatures()) {
            if (feature.name != null && feature.name.matches(".*(wifi|bluetooth|uwb|nfc|thread|telephony|usb).*")) {
                features.add(feature.name.replace("android.hardware.", ""));
            }
        }
        report.add("기능: " + String.join(", ", features));
        for (String name : APPS) {
            try {
                report.add(name + " " + packages.getPackageInfo(name, 0).versionName);
            } catch (PackageManager.NameNotFoundException e) {
                // 없는 앱은 적지 않는다.
            }
        }
        List<String> granted = new ArrayList<>();
        for (String name : BORROWED) {
            if (packages.checkPermission("android.permission." + name, "com.android.shell") == PackageManager.PERMISSION_GRANTED) {
                granted.add(name);
            }
        }
        report.add("adb 셸에 있는 권한: " + String.join(", ", granted));
        bluetooth(context, report);
        wifi(context, report);
        aware(context, report);
    }

    @SuppressLint("MissingPermission")
    private static void bluetooth(Context context, Report report) {
        BluetoothAdapter adapter = context.getSystemService(BluetoothManager.class).getAdapter();
        if (adapter == null || !adapter.isEnabled()) {
            report.add("블루투스가 꺼져 있음");
            return;
        }
        report.add("블루투스: 2M " + adapter.isLe2MPhySupported() + ", Coded " + adapter.isLeCodedPhySupported()
                + ", 확장 광고 " + adapter.isLeExtendedAdvertisingSupported() + ", 광고 여러 개 "
                + adapter.isMultipleAdvertisementSupported());
    }

    private static void wifi(Context context, Report report) {
        WifiManager wifi = context.getSystemService(WifiManager.class);
        report.add("와이파이: 켜짐 " + wifi.isWifiEnabled() + ", 5GHz " + wifi.is5GHzBandSupported() + ", 6GHz "
                + wifi.is6GHzBandSupported() + ", 접속과 핫스팟 함께 " + wifi.isStaApConcurrencySupported());
        report.add("와이파이를 만들 수 있는 채널(MHz): 5GHz " + channels(wifi, WIFI_BAND_5_GHZ_WITH_DFS) + ", 6GHz " + channels(wifi, WIFI_BAND_6_GHZ));
        report.add("시스템이 핫스팟에 허락하는 채널: " + hotspotChannels(wifi));
    }

    /** 핫스팟의 상태를 알려 달라고 하면 무엇을 할 수 있는지부터 온다. 역시 '근처 기기' 권한이면 쓸 수 있다. */
    private static String hotspotChannels(WifiManager wifi) {
        LinkedBlockingQueue<Object> abilities = new LinkedBlockingQueue<>();
        try {
            Class<?> type = Class.forName("android.net.wifi.WifiManager$SoftApCallback");
            Object callback = Proxy.newProxyInstance(type.getClassLoader(), new Class<?>[] {type}, (proxy, method, arguments) -> {
                if (method.getName().equals("onCapabilityChanged")) {
                    abilities.add(arguments[0]);
                }
                return method.getReturnType() == String.class ? "lab" : null;
            });
            WifiManager.class.getMethod("registerLocalOnlyHotspotSoftApCallback", Executor.class, type)
                    .invoke(wifi, (Executor) Runnable::run, callback);
            Object can = abilities.poll(3, TimeUnit.SECONDS);
            WifiManager.class.getMethod("unregisterLocalOnlyHotspotSoftApCallback", type).invoke(wifi, callback);
            if (can == null) {
                return "답이 없음";
            }
            Method channels = can.getClass().getMethod("getSupportedChannelList", int.class);
            return "5GHz " + Arrays.toString((int[]) channels.invoke(can, BAND_5GHZ))
                    + ", 6GHz " + Arrays.toString((int[]) channels.invoke(can, BAND_6GHZ));
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return "멈춤";
        } catch (InvocationTargetException e) {
            return "확인하지 못함(" + e.getCause() + ")";
        } catch (ReflectiveOperationException e) {
            return "확인하지 못함(" + e + ")";
        }
    }

    /** 공개 SDK에 없는 함수라 리플렉션으로 부른다. '근처 기기' 권한이면 쓸 수 있다. */
    private static String channels(WifiManager wifi, int band) {
        try {
            List<String> found = new ArrayList<>();
            for (Object channel : (List<?>) WifiManager.class.getMethod("getAllowedChannels", int.class, int.class)
                    .invoke(wifi, band, OP_MODE_SAP)) {
                found.add(String.valueOf(channel.getClass().getMethod("getFrequencyMhz").invoke(channel)));
            }
            return found.isEmpty() ? "없음" : String.join(" ", found);
        } catch (InvocationTargetException e) {
            return "확인하지 못함(" + e.getCause() + ")";
        } catch (ReflectiveOperationException e) {
            return "확인하지 못함(" + e + ")";
        }
    }

    private static void aware(Context context, Report report) {
        if (!context.getPackageManager().hasSystemFeature(PackageManager.FEATURE_WIFI_AWARE)) {
            report.add("Wi-Fi Aware: 이 탭에 없음");
            return;
        }
        WifiAwareManager manager = context.getSystemService(WifiAwareManager.class);
        report.add("Wi-Fi Aware: 있음, 지금 쓸 수 있음 " + manager.isAvailable());
        AwareTest.describe(manager.getCharacteristics(), report);
    }

    private static String property(String name) {
        try {
            Process process = new ProcessBuilder("getprop", name).start();
            String value = new String(process.getInputStream().readAllBytes(), StandardCharsets.UTF_8).trim();
            return value.isEmpty() ? "없음" : value;
        } catch (IOException e) {
            return "모름";
        }
    }
}
