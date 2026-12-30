package app.hiddenlink.tab;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.os.Handler;
import android.os.Looper;

/** 탭을 다시 켜거나 앱을 업데이트하면 빌린 권한이 사라진다. 나중에 Wi-Fi가 없는 곳에서 막히지 않게 미리 다시 빌린다. */
public final class BootReceiver extends BroadcastReceiver {
    /** PC에서 실행한 명령이 권한을 빌리기에 넉넉한 시간. */
    private static final long PC_COMMAND_MS = 5_000;

    @Override
    public void onReceive(Context context, Intent intent) {
        PermissionService.turnOffLeftDebugging(context);
        if (!SystemPermission.startedByPc()) {
            PermissionService.restore(context);
            return;
        }
        // 강제 종료한 앱에 PC로 권한을 주면, 시스템은 그렇게 켜진 앱에도 부팅 알림을 보낸다. 그 명령이 빌리는지 먼저 본다.
        // 전에 거절당한 명령을 시스템이 다시 붙였을 수도 있는데, 그 명령은 이미 끝나 있어 빌리지 못한다.
        PendingResult broadcast = goAsync();
        new Handler(Looper.getMainLooper()).postDelayed(() -> {
            PermissionService.restore(context);
            broadcast.finish();
        }, PC_COMMAND_MS);
    }
}
