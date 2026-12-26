package app.hiddenlink.probe;

import android.app.Instrumentation;
import android.app.UiAutomation;
import android.os.Bundle;
import android.os.Process;
import android.util.Log;

/**
 * adb 셸에서 am instrument -w 로 붙이면 이 앱의 프로세스가 셸의 권한 하나(-e permission 이름)를 빌린다.
 * finish()를 부르지 않으므로 권한은 프로세스가 살아 있는 동안 이어진다.
 */
public final class ShellGate extends Instrumentation {
    private String permission;

    @Override
    public void onCreate(Bundle arguments) {
        super.onCreate(arguments);
        permission = "android.permission." + arguments.getString("permission");
        start();
    }

    @Override
    public void onStart() {
        super.onStart();
        try {
            getUiAutomation(UiAutomation.FLAG_DONT_USE_ACCESSIBILITY).adoptShellPermissionIdentity(permission);
            Log.i("HLPROBE", "GATE uid=" + Process.myUid() + " pid=" + Process.myPid() + " " + permission + "="
                    + getContext().checkSelfPermission(permission));
        } catch (RuntimeException e) {
            Log.e("HLPROBE", "GATE failed " + e, e);
        }
    }
}
