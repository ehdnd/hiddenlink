package app.hiddenlink.lab;

import android.annotation.SuppressLint;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothManager;
import android.content.Context;
import android.content.pm.FeatureInfo;
import android.content.pm.PackageManager;
import android.net.wifi.WifiManager;
import android.net.wifi.aware.Characteristics;
import android.net.wifi.aware.WifiAwareManager;
import android.os.Build;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.Set;
import java.util.TreeSet;

/** 이 탭이 무엇을 할 수 있는지. 일련번호나 주소처럼 사람을 알아볼 수 있는 것은 적지 않는다. */
final class DeviceInfo {
    private static final String[] APPS = {
            "com.google.android.gms", "com.samsung.android.app.sharelive", "com.samsung.android.aware.service",
            "com.samsung.android.mdx.quickboard", "com.google.android.mosey"};

    private DeviceInfo() {
    }

    static void write(Context context, Report report) {
        report.title("이 탭");
        report.add(Build.MODEL + ", 칩 " + (Build.VERSION.SDK_INT >= 31 ? Build.SOC_MODEL : Build.HARDWARE)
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
        StringBuilder line = new StringBuilder("와이파이: 켜짐 " + wifi.isWifiEnabled() + ", 5GHz " + wifi.is5GHzBandSupported());
        if (Build.VERSION.SDK_INT >= 30) {
            line.append(", 6GHz ").append(wifi.is6GHzBandSupported())
                    .append(", 접속과 핫스팟 함께 ").append(wifi.isStaApConcurrencySupported());
        }
        report.add(line.toString());
    }

    private static void aware(Context context, Report report) {
        if (!context.getPackageManager().hasSystemFeature(PackageManager.FEATURE_WIFI_AWARE)) {
            report.add("Wi-Fi Aware: 이 탭에 없음");
            return;
        }
        WifiAwareManager manager = context.getSystemService(WifiAwareManager.class);
        Characteristics can = manager == null ? null : manager.getCharacteristics();
        if (can == null) {
            report.add("Wi-Fi Aware: 있다고 하지만 정보를 주지 않음");
            return;
        }
        StringBuilder line = new StringBuilder("Wi-Fi Aware: 지금 쓸 수 있음 " + manager.isAvailable()
                + ", 암호 " + can.getSupportedCipherSuites());
        if (Build.VERSION.SDK_INT >= 31) {
            line.append(", 바로 연결 ").append(can.isInstantCommunicationModeSupported());
        }
        if (Build.VERSION.SDK_INT >= 34) {
            line.append(", 짝짓기 ").append(can.isAwarePairingSupported())
                    .append(", 짝짓기 암호 ").append(can.getSupportedPairingCipherSuites());
        }
        report.add(line.toString());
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
