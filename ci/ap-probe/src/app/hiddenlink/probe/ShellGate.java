package app.hiddenlink.probe;

import android.app.Instrumentation;
import android.app.UiAutomation;
import android.os.Bundle;
import android.os.Process;
import android.util.Log;

/**
 * adb 셸에서 am instrument -w 로 붙이면 이 앱의 프로세스가 셸의 테더링 권한을 빌린다.
 * finish()를 부르지 않으므로 권한은 프로세스가 살아 있는 동안 이어진다.
 */
public final class ShellGate extends Instrumentation {
    @Override
    public void onCreate(Bundle arguments) {
        super.onCreate(arguments);
        start();
    }

    @Override
    public void onStart() {
        super.onStart();
        try {
            getUiAutomation(UiAutomation.FLAG_DONT_USE_ACCESSIBILITY)
                    .adoptShellPermissionIdentity("android.permission.TETHER_PRIVILEGED");
            Log.i("HLPROBE", "GATE uid=" + Process.myUid() + " TETHER_PRIVILEGED="
                    + getContext().checkSelfPermission("android.permission.TETHER_PRIVILEGED"));
        } catch (RuntimeException e) {
            Log.e("HLPROBE", "GATE failed " + e, e);
        }
    }
}
