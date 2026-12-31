package app.hiddenlink.tab;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.net.wifi.SoftApConfiguration;
import android.net.wifi.WifiManager;
import android.net.wifi.WifiSsid;
import android.os.Build;
import android.os.Handler;
import android.os.SystemClock;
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
    private static final long SHUTDOWN_POLL_MS = 100;

    // WifiManager에 있지만 공개 SDK에는 없는 이름과 값
    private static final String AP_STATE_CHANGED = "android.net.wifi.WIFI_AP_STATE_CHANGED";
    private static final String EXTRA_AP_STATE = "wifi_state";
    private static final String EXTRA_AP_MODE = "android.net.wifi.extra.WIFI_AP_MODE";
    private static final String EXTRA_AP_INTERFACE = "android.net.wifi.extra.WIFI_AP_INTERFACE_NAME";
    private static final int AP_STATE_DISABLED = 11;
    private static final int AP_STATE_ENABLED = 13;
    private static final int AP_STATE_FAILED = 14;
    private static final int AP_MODE_LOCAL_ONLY = 2;

    /** 시스템이 알려 주는 것들. 앱에 하나씩만 있다. 끊고 바로 다시 시작하면 서비스까지 새로 뜨기 때문이다. link 스레드에서만 쓴다. */
    private static ApShutdown shutdown;
    private static int notes;
    private static java.io.FileOutputStream record;

    /** 임시: 로그에도 적고 파일에도 적는다. 로그는 빠질 수 있다. */
    static void note(String text) {
        String line = "#" + ++notes + " " + text;
        Log.i(TAG, line);
        try {
            record.write((SystemClock.elapsedRealtime() + " " + line + "\n").getBytes(StandardCharsets.UTF_8));
        } catch (java.io.IOException e) {
            Log.e(TAG, "적지 못함", e);
        }
    }
    private static final ApInterface onAir = new ApInterface();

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

    HiddenAp(Context context, WifiManager wifi, Handler link, LinkSettings settings, Listener listener) {
        if (record == null) {
            try {
                record = new java.io.FileOutputStream(new java.io.File(context.getApplicationContext().getFilesDir(), "ap.txt"), true);
            } catch (java.io.IOException e) {
                throw new IllegalStateException(e);
            }
        }
        if (shutdown == null) {
            shutdown = watchShutdown(context.getApplicationContext(), link);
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
        if (shutdown.isGoingOn(SystemClock.elapsedRealtime())) {
            Log.i(TAG, "전에 켠 숨김 Wi-Fi가 다 꺼지기를 기다림");
            note("기다림");
            link.postDelayed(this::start, SHUTDOWN_POLL_MS);
            return;
        }
        note("요청 대역 " + bandsToTry.element() + " on=" + shutdown.on());
        shutdown.requested();
        onAir.changed(null); // 새 Wi-Fi의 이름은 아직 모른다. 옛 Wi-Fi가 꺼졌다는 소식을 놓쳤을 수도 있다.
        try {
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
        note("닫음 reservation=" + (reservation != null) + " on=" + shutdown.on());
        shutdown.closed(SystemClock.elapsedRealtime());
        if (reservation != null) {
            reservation.close();
            reservation = null;
        }
    }

    /** {@code found} 가운데 이 Wi-Fi의 것. */
    List<Net> own(List<Net> found) {
        return onAir.own(found);
    }

    private static ApShutdown watchShutdown(Context app, Handler link) {
        ApShutdown watched = new ApShutdown();
        app.registerReceiver(new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                if (intent != null) { // 임시: 방송이 오지 않는 기기인 셈 친다
                    return;
                }
                note("방송 상태 " + intent.getIntExtra(EXTRA_AP_STATE, 0) + " 방식 " + intent.getIntExtra(EXTRA_AP_MODE, 0) + " 이름 " + intent.getStringExtra(EXTRA_AP_INTERFACE));
                if (intent.getIntExtra(EXTRA_AP_MODE, 0) == AP_MODE_LOCAL_ONLY) {
                    int state = intent.getIntExtra(EXTRA_AP_STATE, 0);
                    watched.changed(state != AP_STATE_DISABLED && state != AP_STATE_FAILED);
                    onAir.changed(state == AP_STATE_ENABLED ? intent.getStringExtra(EXTRA_AP_INTERFACE) : null);
                }
            }
        }, new IntentFilter(AP_STATE_CHANGED), null, link, Context.RECEIVER_NOT_EXPORTED);
        return watched;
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
            // 답을 듣기 전에 닫은 앞의 요청이 아직 시스템에 남아 있다. 답이 오면 onStarted()가 그 Wi-Fi를 끈다.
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
            shutdown.changed(true); // 방송이 늦거나 오지 않는 기기에서도, 끈 뒤에는 기다리게 한다
            note("켜짐 closed=" + closed);
            if (closed) {
                shutdown.closed(SystemClock.elapsedRealtime());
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
            note("실패 closed=" + closed + " 이유 " + reason + (closed ? "" : " 대역 " + bandsToTry.element()));
            if (closed) {
                return;
            }
            Log.w(TAG, "숨김 Wi-Fi 실패: 대역 " + bandsToTry.element() + ", 이유 " + reason);
            if (reservation != null) { // 시스템은 켜져 있던 Wi-Fi가 죽어도 이것을 부른다.
                listener.onWifiStopped();
            } else {
                shutdown.closed(SystemClock.elapsedRealtime());
                tryNextBand(Problem.fromWifiFailure(reason));
            }
        }

        @Override
        public void onStopped() {
            note("멈춤 closed=" + closed);
            if (!closed) {
                listener.onWifiStopped();
            }
        }
    };
}
