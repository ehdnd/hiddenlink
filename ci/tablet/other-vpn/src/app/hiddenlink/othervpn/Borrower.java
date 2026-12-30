package app.hiddenlink.othervpn;

import android.app.Instrumentation;
import android.app.UiAutomation;
import android.os.Bundle;
import android.util.Log;

/**
 * 히든링크와 같은 방법으로 셸의 권한을 빌려, 이 앱을 강제 종료할 때까지 쥐고 있는다.
 * 실행: am instrument -w app.hiddenlink.othervpn/.Borrower
 */
public final class Borrower extends Instrumentation {
    @Override
    public void onCreate(Bundle arguments) {
        super.onCreate(arguments);
        start();
    }

    @Override
    public void onStart() {
        super.onStart();
        getUiAutomation(UiAutomation.FLAG_DONT_USE_ACCESSIBILITY)
                .adoptShellPermissionIdentity("android.permission.NETWORK_SETTINGS");
        Log.i("OtherVpn", "셸의 권한을 빌림");
    }
}
