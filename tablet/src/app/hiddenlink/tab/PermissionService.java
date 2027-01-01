package app.hiddenlink.tab;

import android.Manifest;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.RemoteInput;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.content.pm.ServiceInfo;
import android.net.ConnectivityManager;
import android.net.VpnService;
import android.net.wifi.WifiManager;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.UserManager;
import android.provider.Settings;
import android.util.Log;
import android.widget.Toast;

import java.util.List;
import java.util.function.Consumer;
import java.util.function.IntConsumer;

/**
 * 이 탭의 무선 디버깅에 접속해 {@link SystemPermission}을 빌려 온다. Android 16 이상에서만 쓴다.
 *
 * 처음에는 사용자가 설정 앱에서 페어링 코드 창을 열고, 거기 나온 코드를 이 서비스의 알림에 적는다. 다른 앱으로
 * 넘어가면 코드 창이 닫혀 버려서 알림으로 받는다. 한 번 페어링하면 그 뒤로는 혼자서 빌릴 수 있다.
 *
 * VpnService인 까닭은 {@link HotspotGuard} 하나다. 탭의 앱들이 쓰는 VPN은 {@link LinkService}가 연다.
 */
public final class PermissionService extends VpnService {
    /** 어디까지 왔는가. */
    enum Stage {
        IDLE(R.string.permission_idle, R.string.permission_idle_guide),
        CODE_WINDOW_NEEDED(R.string.permission_code_window_needed,
                R.string.permission_code_window_needed_guide),
        CODE_NEEDED(R.string.permission_code_needed, R.string.permission_code_needed_guide),
        CODE_WRONG(R.string.permission_code_wrong, R.string.permission_code_needed_guide),
        /** 무선 디버깅은 Wi-Fi에 연결되어 있어야 켜진다. */
        WIFI_NEEDED(R.string.wifi_needs_system_permission, R.string.permission_wifi_needed_guide),
        WORKING(R.string.permission_working, R.string.permission_working_guide),
        BORROWED(R.string.permission_borrowed, R.string.permission_borrowed_guide),
        /** 무선 디버깅이 이 앱을 잊었다. 코드로 다시 페어링해야 한다. */
        FORGOTTEN(R.string.permission_forgotten, R.string.permission_forgotten_guide),
        /** 다른 앱이 먼저 빌려 갔다. 그 앱이 끝나야 빌릴 수 있다. */
        TAKEN(R.string.permission_taken, R.string.permission_taken_guide),
        FAILED(R.string.permission_failed, R.string.permission_failed_guide);

        final int title;
        final int guide;

        Stage(int title, int guide) {
            this.title = title;
            this.guide = guide;
        }

        boolean asksForCode() {
            return this == CODE_NEEDED || this == CODE_WRONG;
        }

        boolean isOver() {
            return switch (this) {
                case IDLE, BORROWED, FORGOTTEN, TAKEN, FAILED -> true;
                case CODE_WINDOW_NEEDED, CODE_NEEDED, CODE_WRONG, WIFI_NEEDED, WORKING -> false;
            };
        }
    }

    private static final String TAG = "HiddenLink";
    private static final String ACTION_PAIR = "app.hiddenlink.tab.PAIR";
    private static final String ACTION_CODE = "app.hiddenlink.tab.CODE";
    private static final String ACTION_ALONE = "app.hiddenlink.tab.ALONE";
    private static final String ACTION_CANCEL = "app.hiddenlink.tab.CANCEL_PERMISSION";
    private static final String KEY_CODE = "code";
    private static final String CHANNEL_PAIRING = "pairing";
    private static final String CHANNEL_ALONE = "alone";
    private static final int NOTIFICATION_ID = 2;
    private static final int REMINDER_NOTIFICATION_ID = 3;
    // Settings.Global에 있는 숨은 이름
    private static final String WIRELESS_DEBUGGING = "adb_wifi_enabled";
    private static final String PAIRING_LIFETIME = "adb_allowed_connection_time";
    /** 무선 디버깅을 이 서비스가 켰으므로 끝나면 끈다. 도중에 앱이 강제로 끝나도 남도록 저장해 둔다. */
    private static final String TURNED_ON = "turned_on_wireless_debugging";
    /** 이 네트워크에서 무선 디버깅을 허용할지 시스템이 사용자에게 물을 수 있으므로 넉넉히 기다린다. */
    private static final long CONNECT_TIMEOUT_MS = 60_000;
    /** 탭을 다시 켠 뒤처럼 이 앱의 화면을 보고 있지 않으면 그 물음에 늦게 답할 수 있다. */
    private static final long UNATTENDED_TIMEOUT_MS = 600_000;
    private static final long RETRY_MS = 1_000;
    /**
     * 이때까지 무선 디버깅을 찾지 못하거나 권한을 빌리지 못하면 {@link HotspotGuard}를 푼다. 막아 둔 탓에 안 되는 기기가
     * 있더라도 그 뒤로는 되게 한다.
     */
    private static final long GUARD_MS = 30_000;
    /** 사용자가 설정 앱에서 코드 창까지 찾아가거나, 받지 못한 까닭을 읽고 다시 해야 할 때. */
    private static final long GUARD_BY_USER_MS = 120_000;

    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    // 아래 셋은 메인 스레드에서만 쓴다.
    private static Stage stage = Stage.IDLE;
    private static Consumer<Stage> listener;
    private static PermissionService running;

    private AdbCommand adb;
    private OwnAdb search;
    private int pairingPort;
    private int connectPort;
    private final Runnable retry = this::borrow;
    private final Runnable deadline = () -> finish(Stage.FAILED);
    private final Runnable dropGuard = this::closeGuard;
    private boolean pairing; // 사용자가 설정 앱에서 페어링하고 있다. 아니면 혼자서 빌리는 중이다.
    private WifiWatch wifiWatch;
    private HotspotGuard guard;
    private int lastStartId; // 마지막으로 받은 명령. 아직 하나도 받지 못했으면 0이다

    static Stage stage() {
        return stage;
    }

    static void removeListener(Consumer<Stage> old) {
        if (listener == old) { // 새로 열린 화면이 이미 자기 것을 넣었을 수 있다.
            setListener(null);
        }
    }

    /** 바뀔 때마다 부른다. */
    static void setListener(Consumer<Stage> newListener) {
        listener = newListener;
        if (running != null && MAIN.hasCallbacks(running.deadline)) {
            running.limitWork();
        }
    }

    /** 사용자가 페어링 코드를 적으면 권한을 빌린다. */
    static void startPairing(Context context) {
        context.startForegroundService(command(context, ACTION_PAIR));
    }

    /** 전에 페어링한 적이 있어서 사용자 없이 권한을 다시 빌릴 수 있는가. */
    static boolean canBorrowAlone(Context context) {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA && new AdbCommand(context).hasKey()
                && context.checkSelfPermission(Manifest.permission.WRITE_SECURE_SETTINGS)
                == PackageManager.PERMISSION_GRANTED;
    }

    /** 이미 혼자서 빌리는 중이면 처음부터 다시 한다. */
    static void startAlone(Context context) {
        context.startForegroundService(command(context, ACTION_ALONE));
    }

    /** 사라진 권한을 다시 빌린다. 혼자 빌릴 수 없으면 사용자에게 알린다. */
    static void restore(Context context) {
        LinkSettings settings = new SettingsStore(context).load();
        if (settings.wifiMode() != LinkSettings.WifiMode.BUILT_IN || !SystemPermission.isMissing(context)
                || stage != Stage.IDLE) {
            return;
        }
        if (canBorrowAlone(context)) {
            startAlone(context);
        } else if (!settings.code().isEmpty()) { // 아직 연결해 본 적이 없으면 알리지 않는다.
            remind(context, false);
        }
    }

    /** 권한을 먼저 빌린 다른 앱을 사용자가 끝냈다. 페어링한 적이 없으면 방법을 고르는 데서 다시 시작한다. */
    static void tryAgain(Context context) {
        if (canBorrowAlone(context)) {
            startAlone(context);
        } else {
            publish(Stage.IDLE);
        }
    }

    /** 사용자가 페어링하고 있는가. */
    static boolean isPairing() {
        return running != null && running.pairing;
    }

    /** 사용자가 권한 화면을 닫았다. 페어링은 그만두지만, 혼자서 빌리는 일은 화면이 없어도 계속한다. */
    static void onScreenClosed(Context context) {
        if (isPairing()) {
            cancel(context);
        } else if (running != null && stage.isOver()) {
            running.closeGuard(); // 다시 하지 않고 아이폰 핫스팟으로 인터넷을 쓰려는 것일 수 있다.
        }
    }

    /** 받던 것을 그만두고, 받으라는 알림도 거둔다. */
    static void cancel(Context context) {
        context.getSystemService(NotificationManager.class).cancel(REMINDER_NOTIFICATION_ID);
        if (running != null) {
            context.startService(command(context, ACTION_CANCEL));
        }
    }

    /**
     * 시스템은 페어링한 지 7일이 지나면 그 뒤에 접속했더라도 페어링을 지운다. 개발자 옵션의 'adb 승인 시간 제한 사용
     * 중지'를 켜서 막는다. 개발자 옵션을 끄면 이 설정도 꺼지므로 기회가 있을 때마다 부른다.
     */
    static void keepPairing(Context context) {
        if (canBorrowAlone(context)) {
            changeSetting(context, PAIRING_LIFETIME, 0);
        }
    }

    /**
     * 권한을 받는 도중에 앱이 강제로 끝나서, 이 앱이 켠 무선 디버깅이 켜진 채 남아 있으면 끈다. 그사이 꺼진 것을 사용자가
     * 다시 켰더라도 알 수 없어 한 번은 끄는데, 켜진 채 잊히는 것보다 낫다.
     */
    static void turnOffLeftDebugging(Context context) {
        if (running == null) { // 아니면 지금 쓰고 있고, 다 쓰면 스스로 끈다.
            turnOffOwnDebugging(context);
        }
    }

    private static void turnOffOwnDebugging(Context context) {
        SharedPreferences memory = memory(context);
        if (memory.getBoolean(TURNED_ON, false) && canBorrowAlone(context)) {
            changeSetting(context, WIRELESS_DEBUGGING, 0);
            memory.edit().remove(TURNED_ON).apply();
        }
    }

    /** 이 설정을 못 바꾸게 막은 기기에서는 예외가 나거나 아무 말 없이 그대로다. 그래도 앱은 돌아가야 한다. */
    private static boolean changeSetting(Context context, String name, int value) {
        try {
            Settings.Global.putInt(context.getContentResolver(), name, value);
            return !context.getSystemService(UserManager.class)
                    .hasUserRestriction(UserManager.DISALLOW_DEBUGGING_FEATURES);
        } catch (SecurityException e) {
            Log.w(TAG, "시스템 설정을 바꾸지 못함: " + name, e);
            return false;
        }
    }

    private static SharedPreferences memory(Context context) {
        return context.getSharedPreferences("permission", MODE_PRIVATE);
    }

    /**
     * {@link SystemPermission}이 권한을 빌린 직후에 부른다.
     *
     * @param byApp 이 서비스가 빌렸는가. false면 사용자가 PC에서 명령을 실행한 것이다.
     */
    static void onBorrowed(Context context, boolean byApp) {
        MAIN.post(() -> {
            keepPairing(context);
            context.getSystemService(NotificationManager.class).cancel(REMINDER_NOTIFICATION_ID);
            if (StatusHub.current().problem() == Problem.WIFI_NEEDS_SYSTEM_PERMISSION) {
                // 첫 화면에 남아 있던 멈춘 이유가 사라졌다.
                StatusHub.publish(StatusHub.current().withProblem(null));
            }
            boolean leftIphone = byApp && leaveIphoneHotspot(context);
            // 설정 앱이나 PC 앞에 있는 사용자를 이 앱으로 데려온다. 셸이 붙인 앱은 뒤에 있어도 화면을 띄울 수 있다.
            boolean userIsElsewhere = !byApp || leftIphone || running != null && running.pairing;
            if (running != null) {
                running.finish(Stage.BORROWED);
            } else {
                publish(Stage.BORROWED);
            }
            if (userIsElsewhere) {
                context.startActivity(MainActivity.opening(context));
            }
        });
    }

    /** {@link SystemPermission}이 빌리려 했는데 다른 앱이 먼저 빌려 갔을 때 부른다. */
    static void onTaken(Context context, boolean byApp) {
        MAIN.post(() -> {
            boolean userIsInSettings = isPairing();
            if (running != null) {
                running.finish(Stage.TAKEN);
            } else {
                publish(Stage.TAKEN);
            }
            if (!byApp) { // 사용자는 PC 앞에 있고, 새로 뜬 이 앱에는 화면이 없다.
                context.startActivities(permissionScreen(context));
            } else if (userIsInSettings) {
                context.startActivity(MainActivity.opening(context));
            }
        });
    }

    /** 권한을 받으면 권한 화면은 저절로 닫힌다. 그때 첫 화면이 보이게 함께 연다. */
    private static Intent[] permissionScreen(Context context) {
        return new Intent[] {MainActivity.opening(context), new Intent(context, PermissionActivity.class)};
    }

    /**
     * 권한을 받으려고 잠깐 붙은 아이폰 핫스팟이면 바로 끊고, 다시 붙지 않게 저장된 네트워크에서도 지운다. 붙어 있는
     * 동안의 시간과 용량이 탭의 Wi-Fi 사용량에 남기 때문이다. 집 공유기 같은 다른 Wi-Fi는 건드리지 않고, 아직 붙어
     * 있다고 알리기만 한다. IP 주소를 직접 넣어서 아이폰 핫스팟인지 알아보지 못했을 수도 있다.
     */
    @SuppressWarnings("deprecation") // 빌린 권한이 있으면 옛 API로 사용자가 저장한 네트워크도 지울 수 있다.
    private static boolean leaveIphoneHotspot(Context context) {
        ConnectivityManager connectivity = context.getSystemService(ConnectivityManager.class);
        if (!TabNetworks.onOtherWifi(connectivity)) {
            return false;
        }
        WifiManager wifi = context.getSystemService(WifiManager.class);
        boolean left = TabNetworks.onIphoneHotspot(connectivity)
                && wifi.removeNetwork(wifi.getConnectionInfo().getNetworkId());
        Log.i(TAG, left ? "아이폰 핫스팟에서 끊고 지움" : "Wi-Fi에 그대로 둠");
        Toast.makeText(context, left ? R.string.left_iphone_hotspot : R.string.still_on_wifi,
                Toast.LENGTH_LONG).show();
        return left;
    }

    private static void publish(Stage next) {
        stage = next;
        if (listener != null) {
            listener.accept(next);
        }
    }

    private static Intent command(Context context, String action) {
        return new Intent(context, PermissionService.class).setAction(action);
    }

    @Override
    public void onCreate() {
        super.onCreate();
        running = this;
        adb = new AdbCommand(this);
        NotificationChannel pairingChannel = new NotificationChannel(CHANNEL_PAIRING,
                getString(R.string.permission_channel_pairing), NotificationManager.IMPORTANCE_HIGH);
        pairingChannel.setSound(null, null);
        NotificationManager notifications = getSystemService(NotificationManager.class);
        notifications.createNotificationChannels(List.of(pairingChannel, aloneChannel(this)));
        notifications.cancel(REMINDER_NOTIFICATION_ID);
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        lastStartId = startId;
        switch (intent.getAction()) {
            case ACTION_PAIR -> watchWifi(true);
            case ACTION_CODE -> pair(typedCode(intent));
            case ACTION_ALONE -> {
                watchWifi(false);
                if (!SystemPermission.isMissing(this)) { // 시작하는 사이에 PC에서 받았다.
                    finish(Stage.BORROWED);
                }
            }
            default -> finish(Stage.IDLE);
        }
        return START_NOT_STICKY;
    }

    /** 다른 VPN이 켜졌다. 그 VPN을 끄면서까지 막지는 않는다. 어느 스레드에서든 불릴 수 있다. */
    @Override
    public void onRevoke() {
        MAIN.post(this::closeGuard);
    }

    @Override
    public void onDestroy() {
        stopWatching();
        closeGuard();
        running = null;
        if (!stage.isOver()) { // 시스템이 서비스를 끝냈으면 하던 일은 더 진행되지 않는다.
            publish(Stage.IDLE);
        }
        super.onDestroy();
    }

    private static String typedCode(Intent intent) {
        Bundle typed = RemoteInput.getResultsFromIntent(intent);
        return typed == null ? "" : typed.getCharSequence(KEY_CODE, "").toString().strip();
    }

    /**
     * 시스템은 Wi-Fi가 끊기거나 바뀌면 무선 디버깅을 끈다. 그래서 새로 연결될 때마다 처음부터 다시 한다.
     *
     * @param pairing 사용자가 설정 앱에서 페어링하는가. 아니면 혼자서 빌린다.
     */
    private void watchWifi(boolean pairing) {
        stopWatching();
        this.pairing = pairing;
        show(Stage.WIFI_NEEDED);
        if (guard == null) { // 앞서 받지 못하고 끝났을 때 막아 둔 것이 있으면 이어서 쓴다.
            guard = new HotspotGuard(this);
        }
        wifiWatch = new WifiWatch(this, connected -> {
            stopWork();
            if (!connected) {
                show(Stage.WIFI_NEEDED);
            } else if (pairing) {
                waitForCodeWindow();
            } else {
                turnOnWirelessDebugging();
            }
        });
    }

    // 처음: 페어링

    private void waitForCodeWindow() {
        show(Stage.CODE_WINDOW_NEEDED);
        limitGuard(GUARD_BY_USER_MS);
        searchFor(OwnAdb.PAIRING, port -> {
            MAIN.removeCallbacks(dropGuard, this); // 막은 채로도 되는 기기다.
            pairingPort = port;
            if (stage == Stage.CODE_WINDOW_NEEDED) {
                show(Stage.CODE_NEEDED);
            }
        });
    }

    private void pair(String code) {
        show(Stage.WORKING);
        adb.pair(pairingPort, code, result -> {
            switch (result) {
                case OK -> connect();
                case NOT_ACCEPTED -> show(Stage.CODE_WRONG);
                case FAILED -> waitForCodeWindow(); // 코드 창이 닫혔다.
            }
        });
    }

    // 그다음부터: 혼자서

    private void turnOnWirelessDebugging() {
        keepPairing(this); // 켤 때 오래된 페어링이 지워진다.
        if (Settings.Global.getInt(getContentResolver(), WIRELESS_DEBUGGING, 0) == 0) {
            memory(this).edit().putBoolean(TURNED_ON, true).commit(); // 켜기 전에 적어야 빠뜨리는 순간이 없다.
            if (!changeSetting(this, WIRELESS_DEBUGGING, 1)) {
                finish(Stage.FAILED);
                return;
            }
        }
        connect();
    }

    // 접속해서 빌리기

    private void connect() {
        show(Stage.WORKING);
        limitWork();
        limitGuard(GUARD_MS);
        searchFor(OwnAdb.CONNECT, port -> {
            connectPort = port;
            borrow();
        });
    }

    /** 사용자가 이 앱의 화면을 열거나 닫으면 그때부터 다시 잰다. */
    private void limitWork() {
        MAIN.removeCallbacks(deadline, this);
        MAIN.postDelayed(deadline, this,
                pairing || listener != null ? CONNECT_TIMEOUT_MS : UNATTENDED_TIMEOUT_MS);
    }

    private void limitGuard(long delayMs) {
        MAIN.removeCallbacks(dropGuard, this);
        MAIN.postDelayed(dropGuard, this, delayMs);
    }

    private void closeGuard() {
        if (guard != null) {
            guard.close();
            guard = null;
        }
    }

    /** 성공하면 {@link #onBorrowed}가 불리고 셸 명령은 끝나지 않는다. 명령이 끝났으면 빌리지 못한 것이다. */
    private void borrow() {
        MAIN.removeCallbacks(retry, this);
        adb.shell(connectPort, borrowCommand(), result -> {
            if (result == AdbCommand.Result.NOT_ACCEPTED && !pairing) {
                finish(Stage.FORGOTTEN);
            } else {
                // 이미 닫힌 예전 포트였거나, 방금 페어링한 키를 무선 디버깅이 아직 저장하지 않았다.
                MAIN.postDelayed(retry, this, RETRY_MS);
            }
        });
    }

    /** 다음에 혼자서 무선 디버깅을 켤 수 있는 권한도 함께 받는다. */
    private String borrowCommand() {
        return "pm grant " + getPackageName() + " " + Manifest.permission.WRITE_SECURE_SETTINGS + "; "
                + SystemPermission.shellCommand(this, true);
    }

    private void searchFor(String type, IntConsumer onPort) {
        stopSearching();
        search = new OwnAdb(this, type, getMainExecutor(), onPort);
    }

    private void stopSearching() {
        if (search != null) {
            search.close();
            search = null;
        }
    }

    // 끝내기

    private void finish(Stage last) {
        stopWatching();
        if (last == Stage.FORGOTTEN || last == Stage.TAKEN) { // 사용자가 아이폰 핫스팟에 붙은 채로 다시 할 것이다.
            limitGuard(GUARD_BY_USER_MS);
        } else {
            closeGuard();
        }
        publish(last);
        // 시작 명령이 오는 중이면 끝내지 않고 그 명령을 마저 받는다. startForegroundService로 시작한 서비스를
        // startForeground도 부르기 전에 끝내면 시스템이 앱을 죽인다.
        if (!stopSelfResult(lastStartId)) {
            return;
        }
        stopForeground(STOP_FOREGROUND_REMOVE);
        boolean unnoticed = !pairing && listener == null;
        pairing = false; // guard가 막고 있는 동안에는 시스템이 이 서비스를 끝내지 않는다.
        if (unnoticed && (last == Stage.FORGOTTEN || last == Stage.TAKEN || last == Stage.FAILED)) {
            remind(this, last == Stage.TAKEN);
        }
    }

    private void stopWork() {
        MAIN.removeCallbacksAndMessages(this);
        stopSearching();
        adb.cancel();
    }

    private void stopWatching() {
        stopWork();
        if (wifiWatch != null) {
            wifiWatch.close();
            wifiWatch = null;
        }
        turnOffOwnDebugging(this);
    }

    // 알림

    private void show(Stage next) {
        publish(next);
        startForeground(NOTIFICATION_ID, notification(next),
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE);
    }

    private Notification notification(Stage now) {
        String guide = getString(now.guide);
        Notification.Builder builder = new Notification.Builder(this, pairing ? CHANNEL_PAIRING : CHANNEL_ALONE)
                .setSmallIcon(R.drawable.ic_link)
                .setContentTitle(getString(now.title))
                .setContentText(guide)
                .setStyle(new Notification.BigTextStyle().bigText(guide))
                .setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
                .setOnlyAlertOnce(!now.asksForCode())
                .setShowWhen(false);
        if (now.asksForCode()) {
            // 알림을 눌러 앱이 열리면 설정의 코드 창이 닫힌다. 그래서 누를 곳은 입력 버튼뿐이고, 맨 위에 펼쳐지게 색을 넣는다.
            builder.setColorized(true).setColor(getColor(R.color.accent));
            builder.addAction(new Notification.Action.Builder(null, getString(R.string.permission_type_code),
                    PendingIntent.getForegroundService(this, 0, command(this, ACTION_CODE),
                            PendingIntent.FLAG_MUTABLE | PendingIntent.FLAG_UPDATE_CURRENT))
                    .addRemoteInput(new RemoteInput.Builder(KEY_CODE)
                            .setLabel(getString(R.string.permission_code_hint)).build())
                    .build());
        } else {
            builder.setContentIntent(PendingIntent.getActivity(this, 0,
                    MainActivity.opening(this), PendingIntent.FLAG_IMMUTABLE));
        }
        return builder.addAction(new Notification.Action.Builder(null, getString(R.string.cancel),
                PendingIntent.getService(this, 0, command(this, ACTION_CANCEL), PendingIntent.FLAG_IMMUTABLE))
                .build()).build();
    }

    private static NotificationChannel aloneChannel(Context context) {
        return new NotificationChannel(CHANNEL_ALONE, context.getString(R.string.permission_channel_alone),
                NotificationManager.IMPORTANCE_LOW);
    }

    /**
     * 권한을 받아 두라고 알린다. 나중에 PC도 Wi-Fi도 없는 곳에서야 알게 되면 권한을 받을 길이 없다.
     *
     * @param taken 다른 앱이 먼저 빌려 갔는가
     */
    private static void remind(Context context, boolean taken) {
        String guide = context.getString(taken ? R.string.permission_taken_guide : R.string.permission_gave_up_guide);
        NotificationManager notifications = context.getSystemService(NotificationManager.class);
        notifications.createNotificationChannel(aloneChannel(context));
        notifications.notify(REMINDER_NOTIFICATION_ID, new Notification.Builder(context, CHANNEL_ALONE)
                .setSmallIcon(R.drawable.ic_link)
                .setContentTitle(context.getString(
                        taken ? R.string.permission_taken : R.string.wifi_needs_system_permission))
                .setContentText(guide)
                .setStyle(new Notification.BigTextStyle().bigText(guide))
                .setContentIntent(PendingIntent.getActivities(context, 1, permissionScreen(context),
                        PendingIntent.FLAG_IMMUTABLE))
                .setAutoCancel(true)
                .build());
    }
}
