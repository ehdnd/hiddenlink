package app.hiddenlink.tab;

import android.Manifest;
import android.app.Activity;
import android.app.NotificationManager;
import android.content.ActivityNotFoundException;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.database.ContentObserver;
import android.net.Uri;
import android.net.VpnService;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.provider.Settings;
import android.util.Log;
import android.view.View;
import android.window.OnBackInvokedCallback;
import android.window.OnBackInvokedDispatcher;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/** 하나뿐인 화면. 첫 화면과 설정 화면을 번갈아 보여 주고, 시작하기 전에 필요한 허락을 받는다. */
public final class MainActivity extends Activity {
    private static final String TAG = "HiddenLink";
    private static final int REQUEST_PERMISSIONS = 1;
    private static final int REQUEST_VPN = 2;
    private static final int REQUEST_SYSTEM_PERMISSION = 3;
    private static final long TAP_INTERVAL_MS = 1_000;
    private static final long SHARE_WINDOW_CLOSED_MS = 3_000;
    private static final String STATE_SETTINGS_OPEN = "settings_open";
    private static final String STATE_CODE_POSTPONED = "code_postponed";
    private static final String STATE_TYPED_CODE = "typed_code";
    private static final String STATE_SHARE_WINDOW_OPEN = "share_window_open";

    /** 화면이 열려 있는 동안 탭의 Wi-Fi 스위치가 바뀌면 불린다. */
    private final ContentObserver wifiSwitch =
            new ContentObserver(new Handler(Looper.getMainLooper())) {
        @Override
        public void onChange(boolean selfChange) {
            withdrawNoticeIfSettled();
        }
    };
    private SettingsStore store;
    private MainPage mainPage;
    private SettingsPage settingsPage;
    private boolean settingsOpen;
    private OnBackInvokedCallback closeSettingsOnBack; // Android 13부터 쓴다
    private CodeDialog codeDialog;
    private boolean codePostponed; // 지금 묻는 코드를 사용자가 이미 넣었거나 '나중에'로 미뤘다
    private String typedCode = "";
    private TrialLog trialLog;
    private boolean shareWindowOpen;
    private final Runnable shareWindowClosed = () -> {
        if (hasWindowFocus()) {
            trialLog.add("탭의 공유 창이 닫힘");
            watchShareWindow(false);
        }
    };
    private long lastTapMs = -TAP_INTERVAL_MS;

    /** 시작 아이콘을 누른 것과 같다. 보고 있던 화면이 그대로 앞으로 나온다. */
    static Intent opening(Context context) {
        return context.getPackageManager().getLaunchIntentForPackage(context.getPackageName());
    }

    /** 이 화면을 덮고 있던 시스템의 공유 창까지 닫고 앞으로 나온다. */
    static Intent uncovering(Context context) {
        return new Intent(context, MainActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP | Intent.FLAG_ACTIVITY_SINGLE_TOP);
    }

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        setContentView(R.layout.activity_main);
        store = new SettingsStore(this);
        trialLog = new TrialLog(getFilesDir().toPath());
        mainPage = new MainPage(findViewById(R.id.page_main), this::startOrStop, this::follow);
        settingsPage = new SettingsPage(findViewById(R.id.page_settings));
        findViewById(R.id.open_settings).setOnClickListener(v -> openSettings());
        findViewById(R.id.cancel_settings).setOnClickListener(v -> showSettings(false));
        findViewById(R.id.save_settings).setOnClickListener(v -> saveSettings());
        findViewById(R.id.copy_trial_log).setOnClickListener(v ->
                getSystemService(ClipboardManager.class).setPrimaryClip(
                        ClipData.newPlainText(null, trialLog.read())));
        if (state != null) {
            codePostponed = state.getBoolean(STATE_CODE_POSTPONED);
            typedCode = state.getString(STATE_TYPED_CODE, "");
            watchShareWindow(state.getBoolean(STATE_SHARE_WINDOW_OPEN));
            showSettings(state.getBoolean(STATE_SETTINGS_OPEN));
        }
        LinkSettings now = store.load();
        store.save(new LinkSettings(now.ssid(), now.password(), LinkSettings.WifiMode.AIRDROP, now.band(),
                now.port(), now.phoneAddress(), now.dns(), now.code()));
        LinkService.start(this);
        diagnosis = new android.content.BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                String how = intent.getStringExtra("how");
                Log.i(TAG, "diag " + how);
                switch (how) {
                    case "open" -> startActivity(ShareFile.window());
                    case "openresult" -> startActivityForResult(ShareFile.window(), 9);
                    case "top" -> startActivity(uncovering(MainActivity.this));
                    case "finish" -> finishActivity(9);
                    default -> {
                        finishActivity(9);
                        startActivity(uncovering(MainActivity.this));
                    }
                }
            }
        };
        android.content.IntentFilter filter = new android.content.IntentFilter("diag");
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(diagnosis, filter, Context.RECEIVER_EXPORTED);
        }
    }

    private android.content.BroadcastReceiver diagnosis;

    @Override
    protected void onStart() {
        super.onStart();
        PermissionService.keepPairing(this);
        PermissionService.turnOffLeftDebugging(this);
        takeOverNotice();
        getContentResolver().registerContentObserver(
                Settings.Global.getUriFor(Settings.Global.WIFI_ON), false, wifiSwitch);
        withdrawNoticeIfSettled();
        StatusHub.setListener(this::render);
        render(StatusHub.current());
    }

    @Override
    protected void onStop() {
        StatusHub.setListener(null);
        getContentResolver().unregisterContentObserver(wifiSwitch);
        super.onStop();
    }

    /** 연결이 끝나고 남아 있는 알림을 거두고 화면에서 이어 보여 준다. 그사이 앱이 종료되었어도 알림은 남아 있다. */
    private void takeOverNotice() {
        LinkStatus status = StatusHub.current();
        if (status.running()) {
            return;
        }
        NotificationManager notifications = getSystemService(NotificationManager.class);
        boolean left = Arrays.stream(notifications.getActiveNotifications())
                .anyMatch(shown -> shown.getId() == LinkService.OTHER_WIFI_NOTIFICATION_ID);
        notifications.cancel(LinkService.OTHER_WIFI_NOTIFICATION_ID);
        if (left) {
            StatusHub.publish(status.withOtherWifi(LinkStatus.OtherWifi.LEFT_ON));
        }
    }

    /** 켜져 있다고 알린 탭의 Wi-Fi를 껐거나, 켜 두어야 하는 방식으로 바꿨을 때. */
    private void withdrawNoticeIfSettled() {
        LinkStatus status = StatusHub.current();
        if (status.otherWifi() == LinkStatus.OtherWifi.LEFT_ON
                && (!TabNetworks.isWifiSwitchOn(this)
                || store.load().wifiMode() == LinkSettings.WifiMode.AIRDROP)) {
            StatusHub.publish(status.withOtherWifi(LinkStatus.OtherWifi.NONE));
        }
    }

    @Override
    protected void onSaveInstanceState(Bundle state) {
        super.onSaveInstanceState(state);
        state.putBoolean(STATE_SETTINGS_OPEN, settingsOpen);
        state.putBoolean(STATE_CODE_POSTPONED, codePostponed);
        state.putString(STATE_TYPED_CODE, isAskingForCode() ? codeDialog.typed() : "");
        state.putBoolean(STATE_SHARE_WINDOW_OPEN, shareWindowOpen);
    }

    @Override
    protected void onDestroy() {
        if (codeDialog != null) {
            codeDialog.dismiss();
        }
        watchShareWindow(false);
        unregisterReceiver(diagnosis);
        super.onDestroy();
    }

    private void render(LinkStatus status) {
        mainPage.render(status, store.load(), store.airPairing());
        if (!status.running() && isAskingForCode()) {
            codeDialog.dismiss();
        }
        if (status.headline() != LinkStatus.Headline.CODE_NEEDED) {
            codePostponed = false;
        } else if (!codePostponed && !settingsOpen) {
            askForCode();
        }
    }

    // 시작과 멈춤

    private void startOrStop() {
        long now = SystemClock.elapsedRealtime();
        if (now - lastTapMs < TAP_INTERVAL_MS) {
            return; // 두 번 두드렸을 때 켜자마자 꺼지지 않게 한다.
        }
        lastTapMs = now;
        if (StatusHub.current().running()) {
            LinkService.stop(this);
        } else {
            askPermissions();
        }
    }

    private void askPermissions() {
        List<String> missing = new ArrayList<>();
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (needsNearbyPermission()) {
                missing.add(Manifest.permission.NEARBY_WIFI_DEVICES);
            }
            if (!isGranted(Manifest.permission.POST_NOTIFICATIONS)) {
                missing.add(Manifest.permission.POST_NOTIFICATIONS);
            }
        }
        if (missing.isEmpty()) {
            askVpnConsent();
        } else {
            requestPermissions(missing.toArray(new String[0]), REQUEST_PERMISSIONS);
        }
    }

    @Override
    public void onRequestPermissionsResult(int request, String[] permissions, int[] results) {
        if (request != REQUEST_PERMISSIONS) {
            return;
        }
        if (needsNearbyPermission()) {
            showProblem(Problem.WIFI_NEEDS_PERMISSION);
        } else {
            askVpnConsent(); // 알림 권한은 없어도 연결된다.
        }
    }

    private void askVpnConsent() {
        try {
            Intent consent = VpnService.prepare(this);
            if (consent == null) {
                askSystemPermission();
            } else {
                startActivityForResult(consent, REQUEST_VPN);
            }
        } catch (IllegalStateException | ActivityNotFoundException e) {
            Log.w(TAG, "VPN을 쓸 수 없음", e);
            showProblem(Problem.VPN_FAILED);
        }
    }

    /** VPN 다음에 묻는다. 이 권한을 빌리고 나면 시스템이 VPN을 허락받는 창을 띄우지 않는다. */
    private void askSystemPermission() {
        if (usesBuiltInWifi() && SystemPermission.isMissing(this)) {
            startActivityForResult(new Intent(this, PermissionActivity.class),
                    REQUEST_SYSTEM_PERMISSION);
        } else {
            LinkService.start(this);
        }
    }

    @Override
    protected void onActivityResult(int request, int result, Intent data) {
        if (request == REQUEST_VPN) {
            if (result == RESULT_OK) {
                askSystemPermission();
            } else {
                showProblem(Problem.VPN_NEEDS_CONSENT);
            }
        } else if (request == REQUEST_SYSTEM_PERMISSION) {
            if (result == RESULT_OK) {
                askVpnConsent(); // 설정에 다녀오는 사이 다른 VPN 앱이 켜졌을 수 있다.
            } else {
                showProblem(Problem.WIFI_NEEDS_SYSTEM_PERMISSION);
            }
        }
    }

    /** 시작하지 못한 이유를 보여 준다. 켜져 있는 Wi-Fi 안내는 그대로 둔다. */
    private static void showProblem(Problem problem) {
        StatusHub.publish(StatusHub.current().withProblem(problem));
    }

    private boolean needsNearbyPermission() {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU
                && usesBuiltInWifi() && !isGranted(Manifest.permission.NEARBY_WIFI_DEVICES);
    }

    private boolean usesBuiltInWifi() {
        return store.load().wifiMode() == LinkSettings.WifiMode.BUILT_IN;
    }

    private boolean isGranted(String permission) {
        return checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED;
    }

    // 안내 버튼

    private void follow(Advice.Action action) {
        switch (action) {
            case NONE -> {
            }
            case ENTER_CODE -> askForCode();
            case OPEN_OUR_SETTINGS -> openSettings();
            case GET_SYSTEM_PERMISSION -> askPermissions();
            case OPEN_HOTSPOT_SETTINGS -> open(new Intent("android.settings.TETHER_SETTINGS"));
            case OPEN_WIFI_SETTINGS -> open(new Intent(Settings.ACTION_WIFI_SETTINGS));
            case OPEN_VPN_SETTINGS -> open(new Intent(Settings.ACTION_VPN_SETTINGS));
            case OPEN_SHARE_WINDOW -> openShareWindow();
            case OPEN_APP_PERMISSIONS -> open(new Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.fromParts("package", getPackageName(), null)));
        }
    }

    /** 기기에 따라 없거나 막혀 있는 설정 화면이면 설정 앱의 첫 화면을 연다. */
    private void open(Intent settingsScreen) {
        try {
            startActivity(settingsScreen);
        } catch (ActivityNotFoundException | SecurityException e) {
            Log.w(TAG, "설정 화면을 열지 못함", e);
            startActivity(new Intent(Settings.ACTION_SETTINGS));
        }
    }

    // 탭의 공유 창

    /** 이 창에서 Quick Share가 기기를 찾기 시작하면 에어드롭 통로가 열린다. */
    private void openShareWindow() {
        trialLog.add("탭의 공유 창을 엶");
        watchShareWindow(true);
        startActivity(ShareFile.window());
    }

    /** 기기를 찾는 동안에는 통로가 아주 느리다. 그래서 아이폰을 만나는 대로 창을 닫는다. */
    private void watchShareWindow(boolean open) {
        shareWindowOpen = open;
        StatusHub.setOnPhoneFound(open ? this::closeShareWindow : null);
        getWindow().getDecorView().removeCallbacks(shareWindowClosed);
    }

    private void closeShareWindow() {
        trialLog.add("아이폰을 만나 탭의 공유 창을 닫음");
        watchShareWindow(false);
        startActivity(uncovering(this));
    }

    /** 사용자가 공유 창을 닫았다. 창에서 Quick Share로 넘어가는 사이에도 이 화면이 잠깐 앞에 나온다. */
    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus && shareWindowOpen) {
            getWindow().getDecorView().postDelayed(shareWindowClosed, SHARE_WINDOW_CLOSED_MS);
        }
    }

    // 연결 코드

    private boolean isAskingForCode() {
        return codeDialog != null && codeDialog.isShowing();
    }

    private void askForCode() {
        if (isAskingForCode()) {
            return;
        }
        boolean retry = !store.load().code().isEmpty();
        codeDialog = new CodeDialog(this, retry, typedCode, this::useCode,
                () -> codePostponed = true);
        typedCode = "";
    }

    private void useCode(String code) {
        codePostponed = true;
        store.save(store.load().withCode(code));
        LinkService.start(this);
    }

    // 설정 화면

    private void openSettings() {
        settingsPage.fill(store.load());
        showSettings(true);
    }

    private void saveSettings() {
        LinkSettings changed = settingsPage.read(store.load());
        if (changed == null) {
            return;
        }
        store.save(changed);
        if (settingsPage.wantsNewPairing()) {
            store.renewAirPairing();
        }
        if (StatusHub.current().running()) {
            LinkService.start(this);
        } else {
            showProblem(null); // 앞서 멈춘 이유는 바꾸기 전 설정의 것이다.
            withdrawNoticeIfSettled();
        }
        showSettings(false);
    }

    private void showSettings(boolean show) {
        if (show == settingsOpen) {
            return;
        }
        settingsOpen = show;
        findViewById(R.id.page_main).setVisibility(show ? View.GONE : View.VISIBLE);
        settingsPage.show(show);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (show) {
                closeSettingsOnBack = () -> showSettings(false);
                getOnBackInvokedDispatcher().registerOnBackInvokedCallback(
                        OnBackInvokedDispatcher.PRIORITY_DEFAULT, closeSettingsOnBack);
            } else {
                getOnBackInvokedDispatcher().unregisterOnBackInvokedCallback(closeSettingsOnBack);
            }
        }
        render(StatusHub.current()); // 설정을 보는 동안 미뤄 둔 코드 입력 창을 띄운다.
    }

    /** Android 12 이하에서만 불린다. 그 뒤로는 closeSettingsOnBack이 맡는다. */
    @Override
    @SuppressWarnings("deprecation")
    public void onBackPressed() {
        if (settingsOpen) {
            showSettings(false);
        } else {
            super.onBackPressed();
        }
    }
}
