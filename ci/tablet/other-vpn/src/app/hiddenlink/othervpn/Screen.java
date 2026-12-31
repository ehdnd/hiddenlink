package app.hiddenlink.othervpn;

import android.app.Activity;
import android.content.Intent;
import android.net.VpnService;
import android.os.Bundle;
import android.util.Log;

/**
 * 열면 VPN 자리를 가져가고 곧바로 닫힌다. on이 true이면 VPN까지 켠다.
 * 사용자가 할 허락은 adb로 대신한다: appops set app.hiddenlink.othervpn ACTIVATE_VPN allow
 */
public final class Screen extends Activity {
    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        boolean prepared = VpnService.prepare(this) == null;
        Log.i("OtherVpn", prepared ? "VPN 자리를 가져옴" : "VPN을 허락받지 못함");
        if (prepared && getIntent().getBooleanExtra("on", false)) {
            startService(new Intent(this, OtherVpn.class).putExtras(getIntent()));
        }
        finish();
    }
}
