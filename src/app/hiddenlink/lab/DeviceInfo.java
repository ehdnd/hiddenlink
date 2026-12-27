package app.hiddenlink.lab;

import android.content.Context;
import android.content.pm.PackageManager;
import android.os.Build;

/** 어느 탭의 기록인지. 일련번호나 주소처럼 사람을 알아볼 수 있는 것은 적지 않는다. */
final class DeviceInfo {
    private static final String[] APPS = {"com.google.android.gms", "com.samsung.android.app.sharelive", "com.google.android.mosey"};

    private DeviceInfo() {
    }

    static void write(Context context, Report report) {
        report.title("이 탭: " + Build.MODEL + ", Android " + Build.VERSION.RELEASE + ", 보안 패치 " + Build.VERSION.SECURITY_PATCH);
        for (String name : APPS) {
            try {
                report.add(name + " " + context.getPackageManager().getPackageInfo(name, 0).versionName);
            } catch (PackageManager.NameNotFoundException e) {
                report.add(name + " 없음");
            }
        }
    }
}
