package app.hiddenlink.lab;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.os.IBinder;
import android.os.PowerManager;

import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/** 시험하는 동안 다른 앱의 화면이 위에 떠도 시스템이 이 앱을 멈추거나 화면을 끄지 않게 한다. */
public final class LabService extends Service {
    private static final long LONGEST_MS = 40 * 60_000;

    private static volatile CountDownLatch shown = new CountDownLatch(1);

    private PowerManager.WakeLock screen;

    /** 알림이 뜰 때까지 기다린다. 그 전에 {@link #end}를 부르면 시스템이 앱을 죽인다. */
    static void begin(Context context) throws InterruptedException {
        shown = new CountDownLatch(1);
        context.startForegroundService(new Intent(context, LabService.class));
        shown.await(10, TimeUnit.SECONDS);
    }

    static void end(Context context) {
        context.stopService(new Intent(context, LabService.class));
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int id) {
        String channel = "lab";
        getSystemService(NotificationManager.class).createNotificationChannel(
                new NotificationChannel(channel, getString(R.string.running), NotificationManager.IMPORTANCE_LOW));
        startForeground(1, new Notification.Builder(this, channel).setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
                .setContentTitle(getString(R.string.running)).build(), ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE);
        shown.countDown();
        return START_NOT_STICKY;
    }

    /** 창에 거는 설정은 그 창이 보이는 동안에만 듣는다. 퀵쉐어가 위에 있을 때도 켜 두려면 이 낡은 방법뿐이다. */
    @Override
    @SuppressWarnings("deprecation")
    public void onCreate() {
        screen = getSystemService(PowerManager.class).newWakeLock(PowerManager.SCREEN_DIM_WAKE_LOCK, "hiddenlink:lab");
        screen.acquire(LONGEST_MS);
    }

    @Override
    public void onDestroy() {
        if (screen.isHeld()) {
            screen.release();
        }
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}
