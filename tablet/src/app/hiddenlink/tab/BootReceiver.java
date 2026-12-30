package app.hiddenlink.tab;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/** 탭을 다시 켜거나 앱을 업데이트하면 빌린 권한이 사라진다. 나중에 Wi-Fi가 없는 곳에서 막히지 않게 미리 다시 빌린다. */
public final class BootReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context context, Intent intent) {
        PermissionService.turnOffLeftDebugging(context);
        boolean needed = new SettingsStore(context).load().wifiMode() == LinkSettings.WifiMode.BUILT_IN
                && SystemPermission.isMissing(context);
        // 강제 종료한 앱에 PC로 권한을 주면, 시스템은 그렇게 켜진 앱에도 부팅 알림을 보낸다.
        if (needed && !SystemPermission.startedByPc() && PermissionService.canBorrowAlone(context)
                && PermissionService.stage() == PermissionService.Stage.IDLE) {
            PermissionService.startAlone(context);
        }
    }
}
