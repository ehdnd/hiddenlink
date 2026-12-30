package app.hiddenlink.othervpn;

import android.app.Instrumentation;
import android.app.UiAutomation;
import android.os.Bundle;
import android.util.Log;

/**
 * 히든링크와 같은 방법으로 셸의 권한을 빌려, 이 앱을 강제 종료할 때까지 쥐고 있는다. tool을 주면 uiautomator처럼 화면을
 * 대신 조작하는 도구로 붙는다.
 * 실행: am instrument -w [-e tool true] app.hiddenlink.othervpn/.Borrower
 */
public final class Borrower extends Instrumentation {
    private int flags;

    @Override
    public void onCreate(Bundle arguments) {
        super.onCreate(arguments);
        flags = arguments.containsKey("tool") ? 0 : UiAutomation.FLAG_DONT_USE_ACCESSIBILITY;
        start();
    }

    @Override
    public void onStart() {
        super.onStart();
        getUiAutomation(flags).adoptShellPermissionIdentity("android.permission.NETWORK_SETTINGS");
        Log.i("OtherVpn", "셸의 권한을 빌림");
    }
}
