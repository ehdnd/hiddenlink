package app.hiddenlink.tab;

import android.app.Instrumentation;
import android.app.UiAutomation;
import android.content.ComponentName;
import android.content.Context;
import android.content.pm.PackageManager;
import android.os.Build;
import android.os.Bundle;
import android.os.ParcelFileDescriptor;
import android.util.Log;

import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;

/**
 * 숨김 Wi-Fi에 필요한 시스템 권한을 adb 셸에게서 빌린다.
 *
 * Android 16부터 시스템은 NETWORK_SETTINGS 권한이 없는 앱의 Wi-Fi 이름과 숨김 설정을 버린다. 앱이 직접 받을 수
 * 있는 권한이 아니지만, 셸이 이 클래스를 am instrument로 붙이면 셸의 권한을 이 프로세스가 대신 쓸 수 있다.
 * 빌린 권한은 프로세스가 끝날 때까지 남는다. adb는 꺼도 되고, 탭을 다시 켜면 다시 빌려야 한다.
 */
public final class SystemPermission extends Instrumentation {
    private static final String TAG = "HiddenLink";
    private static final String NAME = "android.permission.NETWORK_SETTINGS";
    private static final String BY_APP = "by_app";
    private static volatile boolean startedByPc;
    private boolean byApp;

    static boolean isMissing(Context context) {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA
                && context.checkSelfPermission(NAME) != PackageManager.PERMISSION_GRANTED;
    }

    /**
     * 셸에서 실행하면 권한을 빌려주는 명령. 빌려준 뒤에는 강제로 끝내도 된다.
     *
     * @param byApp 켜져 있는 앱이 자기 무선 디버깅으로 실행한다. false면 PC에서 실행하는 명령이고, 앱을 다시 띄운다.
     */
    static String shellCommand(Context context, boolean byApp) {
        return "am instrument -w " + (byApp ? "--no-restart -e " + BY_APP + " 1 " : "")
                + new ComponentName(context, SystemPermission.class).flattenToShortString();
    }

    /** PC에서 실행한 명령이 이 앱을 띄웠는가. 권한은 그 명령이 받아 온다. */
    static boolean startedByPc() {
        return startedByPc;
    }

    @Override
    public void onCreate(Bundle arguments) {
        super.onCreate(arguments);
        byApp = arguments != null && arguments.containsKey(BY_APP);
        startedByPc |= !byApp;
        start();
    }

    @Override
    public void onStart() {
        super.onStart();
        try {
            // 둘째 플래그가 없으면 시스템이 TalkBack 같은 접근성 서비스를 모두 끈다.
            UiAutomation shell = getUiAutomation(UiAutomation.FLAG_DONT_USE_ACCESSIBILITY
                    | UiAutomation.FLAG_DONT_SUPPRESS_ACCESSIBILITY_SERVICES);
            allowVpnFor(shell);
            shell.adoptShellPermissionIdentity(NAME);
            // finish()를 부르면 권한이 돌아가므로 부르지 않는다.
            PermissionService.onBorrowed(getTargetContext(), byApp);
        } catch (SecurityException | IllegalStateException e) {
            // 셸은 권한을 한 번에 한 앱에만 빌려준다. 화면을 대신 조작하는 도구가 셸에 붙어 있어도 빌릴 수 없다.
            Log.w(TAG, "셸의 권한을 다른 앱이 빌리고 있음", e);
            PermissionService.onTaken(getTargetContext(), byApp);
        } catch (RuntimeException e) {
            // 권한을 받아 올 셸 명령이 이미 끝났다. 붙는 도중에 끊겼거나, 전에 거절당한 명령을 시스템이 새로 뜬 앱에 다시
            // 붙인 것이다. 거절당한 뒤 새 명령으로 빌리면, 시스템은 앞의 명령을 탭을 다시 켤 때까지 잊지 않는다.
            Log.w(TAG, "셸 명령이 이미 끝나 권한을 빌리지 못함", e);
            startedByPc = false;
        }
    }

    /** 셸의 권한을 빌린 앱이 VPN을 열면, 시스템은 사용자가 이 앱이 아니라 셸에 VPN을 허용했는지를 본다. */
    private static void allowVpnFor(UiAutomation shell) {
        try (InputStream output = new ParcelFileDescriptor.AutoCloseInputStream(
                shell.executeShellCommand("appops set com.android.shell ACTIVATE_VPN allow"))) {
            Log.i(TAG, "셸에 VPN을 허용함 " + new String(output.readAllBytes(), StandardCharsets.UTF_8));
        } catch (IOException e) {
            Log.w(TAG, "셸에 VPN을 허용하지 못함", e);
        }
    }
}
