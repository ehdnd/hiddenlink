package app.hiddenlink.tab;

import android.net.wifi.SoftApConfiguration;
import android.net.wifi.WifiManager;
import android.net.wifi.WifiSsid;
import android.os.Build;
import android.os.Handler;
import android.util.Log;

import java.lang.reflect.InvocationTargetException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.Arrays;
import java.util.Deque;
import java.util.List;
import java.util.concurrent.Executor;

/**
 * 이름을 숨긴 Wi-Fi 하나를 켜고 끈다 (Android 13 이상).
 *
 * 이름, 비밀번호, 숨김 여부를 정하는 설정과 그 설정으로 켜는 메서드는 공개 SDK에 없는 시스템 API라서
 * 리플렉션으로 부른다. '근처 기기' 권한이 있는 일반 앱도 쓸 수 있다.
 */
final class HiddenAp {
    /** 모두 {@link #link} 스레드에서 불린다. */
    interface Listener {
        /** 이름이 숨겨진 것을 확인한 뒤에만 불린다. */
        void onWifiStarted();

        void onWifiFailed(Problem problem);

        /** 켜져 있던 Wi-Fi를 시스템이 껐다. 다른 Wi-Fi를 켜기 전에 {@link #close}를 불러야 한다. */
        void onWifiStopped();
    }

    private static final String TAG = "HiddenLink";
    private static final int BUSY_RETRIES = 10;
    private static final long BUSY_RETRY_MS = 500;

    private final WifiManager wifi; // 시스템 콜백은 이 객체를 약하게만 참조하므로 여기서 붙잡아 둔다.
    private final Handler link;
    private final Listener listener;
    private final LinkSettings settings;
    private final Deque<Integer> bandsToTry;
    private int busyRetriesLeft = BUSY_RETRIES;
    /**
     * 닫지 않은 채 참조를 놓으면 나중에 가비지 컬렉터가 닫는데, 그때 켜져 있는 Wi-Fi가 꺼진다.
     * 이미 멈춘 Wi-Fi의 것도 마찬가지라서 새로 켜기 전에 꼭 닫는다.
     */
    private WifiManager.LocalOnlyHotspotReservation reservation;
    private boolean closed;

    private static boolean watching;
    HiddenAp(android.content.Context context, WifiManager wifi, Handler link, LinkSettings settings, Listener listener) {
        if (!watching) {
            watching = true;
            context.getApplicationContext().registerReceiver(new android.content.BroadcastReceiver() {
                @Override public void onReceive(android.content.Context c, android.content.Intent intent) {
                    Log.i(TAG, "@방송 상태 " + intent.getIntExtra("wifi_state", 0) + " 방식 " + intent.getIntExtra("android.net.wifi.extra.WIFI_AP_MODE", 0) + " " + intent.getExtras().keySet());
                }
            }, new android.content.IntentFilter("android.net.wifi.WIFI_AP_STATE_CHANGED"), null, link, android.content.Context.RECEIVER_NOT_EXPORTED);
        }
        this.wifi = wifi;
        this.link = link;
        this.settings = settings;
        this.listener = listener;
        this.bandsToTry = new ArrayDeque<>(switch (settings.band()) {
            case AUTO -> List.of(SoftApConfiguration.BAND_5GHZ, SoftApConfiguration.BAND_2GHZ);
            case GHZ_5 -> List.of(SoftApConfiguration.BAND_5GHZ);
            case GHZ_2 -> List.of(SoftApConfiguration.BAND_2GHZ);
        });
    }

    void start() {
        if (closed) {
            return;
        }
        try {
            Log.i(TAG, "@요청 대역 " + bandsToTry.element());
            request(configuration(settings, bandsToTry.element()));
        } catch (InvocationTargetException e) {
            handleRefusal(e.getCause());
        } catch (ReflectiveOperationException e) {
            Log.w(TAG, "숨김 Wi-Fi를 켜는 시스템 API가 없음", e);
            listener.onWifiFailed(Problem.WIFI_UNSUPPORTED);
        } catch (RuntimeException e) {
            handleRefusal(e);
        }
    }

    void close() {
        closed = true;
        Log.i(TAG, "@닫음 reservation=" + (reservation != null));
        if (reservation != null) {
            reservation.close();
            reservation = null;
        }
    }

    static SoftApConfiguration configuration(LinkSettings settings, int band)
            throws ReflectiveOperationException {
        Class<?> type = Class.forName("android.net.wifi.SoftApConfiguration$Builder");
        Object builder = type.getConstructor().newInstance();
        try {
            type.getMethod("setWifiSsid", WifiSsid.class)
                    .invoke(builder, WifiSsid.fromBytes(ssidBytes(settings)));
        } catch (NoSuchMethodException e) {
            type.getMethod("setSsid", String.class).invoke(builder, settings.ssid());
        }
        type.getMethod("setPassphrase", String.class, int.class).invoke(builder,
                settings.password(), SoftApConfiguration.SECURITY_TYPE_WPA2_PSK);
        type.getMethod("setHiddenSsid", boolean.class).invoke(builder, true);
        type.getMethod("setAutoShutdownEnabled", boolean.class).invoke(builder, false);
        type.getMethod("setBand", int.class).invoke(builder, band);
        return (SoftApConfiguration) type.getMethod("build").invoke(builder);
    }

    private void request(SoftApConfiguration config) throws ReflectiveOperationException {
        Executor executor = link::post;
        try {
            WifiManager.class.getMethod("startLocalOnlyHotspot", SoftApConfiguration.class,
                            Executor.class, WifiManager.LocalOnlyHotspotCallback.class)
                    .invoke(wifi, config, executor, callback);
        } catch (NoSuchMethodException | InvocationTargetException e) {
            boolean blocked = e instanceof NoSuchMethodException
                    || e.getCause() instanceof SecurityException;
            if (!blocked || Build.VERSION.SDK_INT < Build.VERSION_CODES.BAKLAVA) {
                throw e;
            }
            Log.w(TAG, "시스템 API가 막혀 있어 공개 API로 시도", e);
            wifi.startLocalOnlyHotspotWithConfiguration(config, executor, callback);
        }
    }

    private void handleRefusal(Throwable cause) {
        Log.w(TAG, "숨김 Wi-Fi 요청이 거절됨", cause);
        if (cause instanceof SecurityException) {
            listener.onWifiFailed(Problem.WIFI_UNSUPPORTED);
        } else if (cause instanceof IllegalStateException && busyRetriesLeft-- > 0) {
            // 방금 끈 Wi-Fi가 시스템에서 아직 정리되지 않았다.
            link.postDelayed(this::start, BUSY_RETRY_MS);
        } else {
            tryNextBand(Problem.WIFI_START_FAILED);
        }
    }

    private void tryNextBand(Problem problem) {
        bandsToTry.remove();
        if (bandsToTry.isEmpty()) {
            listener.onWifiFailed(problem);
        } else {
            start();
        }
    }

    private boolean isOurHiddenNetwork(SoftApConfiguration running) {
        WifiSsid ssid = running.getWifiSsid();
        return running.isHiddenSsid() && ssid != null
                && Arrays.equals(ssid.getBytes(), ssidBytes(settings));
    }

    private static byte[] ssidBytes(LinkSettings settings) {
        return settings.ssid().getBytes(StandardCharsets.UTF_8);
    }

    private final WifiManager.LocalOnlyHotspotCallback callback =
            new WifiManager.LocalOnlyHotspotCallback() {
        @Override
        public void onStarted(WifiManager.LocalOnlyHotspotReservation started) {
            Log.i(TAG, "@켜짐 closed=" + closed);
            if (closed) {
                started.close();
            } else if (isOurHiddenNetwork(started.getSoftApConfiguration())) {
                reservation = started;
                listener.onWifiStarted();
            } else {
                started.close();
                Log.e(TAG, "이름이 숨겨지지 않아 바로 껐음");
                listener.onWifiFailed(Problem.WIFI_NAME_VISIBLE);
            }
        }

        @Override
        public void onFailed(int reason) {
            Log.i(TAG, "@실패 closed=" + closed + " 이유 " + reason);
            if (closed) {
                return;
            }
            Log.w(TAG, "숨김 Wi-Fi 실패: 대역 " + bandsToTry.element() + ", 이유 " + reason);
            if (reservation != null) { // 시스템은 켜져 있던 Wi-Fi가 죽어도 이것을 부른다.
                listener.onWifiStopped();
            } else {
                tryNextBand(Problem.fromWifiFailure(reason));
            }
        }

        @Override
        public void onStopped() {
            Log.i(TAG, "@멈춤 closed=" + closed);
            if (!closed) {
                listener.onWifiStopped();
            }
        }
    };
}
