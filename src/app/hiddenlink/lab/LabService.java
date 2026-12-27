package app.hiddenlink.lab;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.os.IBinder;

/** 시험하는 동안 다른 앱의 화면이 위에 떠도 시스템이 이 앱을 멈추지 않게 한다. */
public final class LabService extends Service {
    @Override
    public int onStartCommand(Intent intent, int flags, int id) {
        String channel = "lab";
        getSystemService(NotificationManager.class).createNotificationChannel(
                new NotificationChannel(channel, getString(R.string.running), NotificationManager.IMPORTANCE_LOW));
        startForeground(1, new Notification.Builder(this, channel).setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
                .setContentTitle(getString(R.string.running)).build(), ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE);
        return START_NOT_STICKY;
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}
