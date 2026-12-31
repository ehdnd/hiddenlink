package app.hiddenlink.othervpn;

import android.content.Intent;
import android.content.pm.PackageManager;
import android.net.VpnService;
import android.os.ParcelFileDescriptor;
import android.util.Log;

/** 받은 통신을 어디로도 보내지 않는 VPN. except로 앱의 이름을 주면 그 앱의 통신은 받지 않는다. */
public final class OtherVpn extends VpnService {
    private ParcelFileDescriptor vpn; // 놓치면 VPN이 닫힌다

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        Builder builder = new Builder().addAddress("10.99.0.1", 32).addRoute("0.0.0.0", 0);
        String except = intent.getStringExtra("except");
        try {
            if (except != null) {
                builder.addDisallowedApplication(except);
            }
        } catch (PackageManager.NameNotFoundException e) {
            throw new IllegalArgumentException(e);
        }
        vpn = builder.establish();
        Log.i("OtherVpn", vpn != null ? "VPN을 켬" : "VPN을 켜지 못함");
        return START_NOT_STICKY;
    }
}
