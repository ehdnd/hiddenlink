package app.hiddenlink.tab;

import android.app.Activity;
import android.app.NotificationManager;
import android.content.ActivityNotFoundException;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Intent;
import android.database.ContentObserver;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.provider.Settings;
import android.util.Log;
import android.view.View;
import android.widget.Button;
import android.widget.TextView;

/** {@link SystemPermission}을 받는 화면. 받으면 RESULT_OK로 저절로 닫힌다. */
public final class PermissionActivity extends Activity {
    private static final String TAG = "HiddenLink";

    private final Handler main = new Handler(Looper.getMainLooper());
    private final ContentObserver developerWatch = new ContentObserver(main) {
        @Override
        public void onChange(boolean selfChange) {
            render();
        }
    };
    private TextView headline;
    private TextView guide;
    private Button action;
    private StepCard wifi;
    private StepCard developer;
    private StepCard pairing;
    private boolean onWifi;
    private ConnectivityManager.NetworkCallback wifiWatch;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        setContentView(R.layout.activity_permission);
        headline = findViewById(R.id.headline);
        guide = findViewById(R.id.guide);
        action = findViewById(R.id.permission_action);
        wifi = new StepCard(findViewById(R.id.step_permission_wifi), 1, R.string.permission_step_wifi);
        developer = new StepCard(findViewById(R.id.step_permission_developer), 2,
                R.string.permission_step_developer);
        pairing = new StepCard(findViewById(R.id.step_permission_pairing), 3,
                R.string.permission_step_pairing);
        findViewById(R.id.close_permission).setOnClickListener(v -> finish());
        String command = "adb shell " + SystemPermission.shellCommand(this, false);
        this.<TextView>findViewById(R.id.permission_command).setText(command);
        findViewById(R.id.copy_permission_command).setOnClickListener(v ->
                getSystemService(ClipboardManager.class).setPrimaryClip(ClipData.newPlainText(null, command)));
        if (state == null && !PermissionService.isPairing() && PermissionService.canBorrowAlone(this)) {
            PermissionService.startAlone(this);
        }
    }

    @Override
    protected void onStart() {
        super.onStart();
        PermissionService.setListener(stage -> render());
        getContentResolver().registerContentObserver(
                Settings.Global.getUriFor(Settings.Global.DEVELOPMENT_SETTINGS_ENABLED), false, developerWatch);
        watchWifi();
        render();
    }

    /** 분할 화면이면 설정에 다녀와도 onStart는 불리지 않는다. */
    @Override
    public void onTopResumedActivityChanged(boolean isTop) {
        if (isTop) {
            render();
        }
    }

    @Override
    protected void onStop() {
        PermissionService.setListener(null);
        getContentResolver().unregisterContentObserver(developerWatch);
        getSystemService(ConnectivityManager.class).unregisterNetworkCallback(wifiWatch);
        super.onStop();
    }

    @Override
    protected void onDestroy() {
        if (isFinishing() && PermissionService.isPairing()) { // 혼자서 빌리는 일은 화면이 없어도 계속한다.
            PermissionService.cancel(this);
        }
        super.onDestroy();
    }

    private void watchWifi() {
        onWifi = false;
        wifiWatch = new ConnectivityManager.NetworkCallback() {
            @Override
            public void onAvailable(Network network) {
                onWifi = true;
                render();
            }

            @Override
            public void onLost(Network network) {
                onWifi = false;
                render();
            }
        };
        getSystemService(ConnectivityManager.class).registerNetworkCallback(new NetworkRequest.Builder()
                        .addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build(), wifiWatch, main);
    }

    private void render() {
        if (!SystemPermission.isMissing(this)) {
            setResult(RESULT_OK);
            finish();
            return;
        }
        boolean developerOptions = Settings.Global.getInt(getContentResolver(),
                Settings.Global.DEVELOPMENT_SETTINGS_ENABLED, 0) != 0;
        renderSteps(developerOptions);

        PermissionService.Stage stage = PermissionService.stage();
        if (stage == PermissionService.Stage.WORKING) {
            advise(stage.title, getString(stage.guide), 0, null);
        } else if (!onWifi) {
            advise(R.string.permission_wifi_needed, getString(R.string.permission_wifi_needed_guide),
                    R.string.permission_open_wifi, new Intent(Settings.ACTION_WIFI_SETTINGS));
        } else if (!developerOptions) {
            advise(R.string.permission_developer_needed,
                    getString(R.string.permission_developer_needed_guide),
                    R.string.permission_open_about, new Intent(Settings.ACTION_DEVICE_INFO_SETTINGS));
        } else if (!getSystemService(NotificationManager.class).areNotificationsEnabled()) {
            advise(R.string.permission_notification_needed,
                    getString(R.string.permission_notification_needed_guide),
                    R.string.permission_open_notifications,
                    new Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                            .putExtra(Settings.EXTRA_APP_PACKAGE, getPackageName()));
        } else {
            String next = getString(stage.guide);
            advise(stage.title, stage.isOver()
                            ? next + "\n" + getString(R.string.permission_pairing_steps) : next,
                    R.string.permission_open_debugging, wirelessDebuggingScreen());
        }
    }

    private void renderSteps(boolean developerOptions) {
        wifi.show(onWifi ? LinkStatus.Step.DONE : LinkStatus.Step.NEEDS_USER,
                onWifi ? R.string.permission_wifi_on : R.string.permission_wifi_off, "");
        developer.show(developerOptions ? LinkStatus.Step.DONE : LinkStatus.Step.NEEDS_USER,
                developerOptions ? R.string.permission_developer_on : R.string.permission_developer_off, "");
        boolean working = PermissionService.stage() == PermissionService.Stage.WORKING;
        pairing.show(working ? LinkStatus.Step.WORKING
                        : onWifi && developerOptions ? LinkStatus.Step.NEEDS_USER : LinkStatus.Step.OFF,
                working ? R.string.permission_pairing_on : R.string.permission_pairing_off, "");
    }

    private void advise(int title, String text, int button, Intent screen) {
        headline.setText(title);
        guide.setText(text);
        action.setVisibility(button == 0 ? View.GONE : View.VISIBLE);
        if (button != 0) {
            action.setText(button);
            action.setOnClickListener(v -> open(screen));
        }
    }

    /** 개발자 옵션에서 무선 디버깅 줄이 보이게 연다. */
    private static Intent wirelessDebuggingScreen() {
        return new Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS)
                .putExtra(":settings:fragment_args_key", "toggle_adb_wireless");
    }

    private void open(Intent screen) {
        if (Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS.equals(screen.getAction())
                && PermissionService.stage().isOver()) {
            PermissionService.startPairing(this);
        }
        // 권한을 받으면 이 앱을 앞으로 가져온다. 그때 설정 화면이 이 앱 위에 남지 않게 따로 연다.
        try {
            startActivity(screen.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
        } catch (ActivityNotFoundException | SecurityException e) {
            Log.w(TAG, "설정 화면을 열지 못함", e);
            startActivity(new Intent(Settings.ACTION_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
        }
    }
}
