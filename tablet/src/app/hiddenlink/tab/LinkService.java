package app.hiddenlink.tab;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.net.VpnService;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Looper;
import android.provider.Settings;

/**
 * 화면을 닫아도 연결을 유지하는 서비스.
 * 명령은 메인 스레드로 들어오고, 실제 일은 LINK 스레드 하나에서 차례로 하므로 서로 겹치지 않는다.
 */
public final class LinkService extends VpnService {
    private static final String ACTION_START = "app.hiddenlink.tab.START";
    private static final String ACTION_STOP = "app.hiddenlink.tab.STOP";
    private static final String CHANNEL = "link";
    private static final String CHANNEL_OTHER_WIFI = "other_wifi";
    private static final int NOTIFICATION_ID = 1;
    static final int OTHER_WIFI_NOTIFICATION_ID = 4; // 2와 3은 PermissionService가 쓴다

    /**
     * 서비스가 끝나도 멈추지 않는다. 켜는 도중에 끊으면 Wi-Fi가 켜졌다는 시스템의 응답이 나중에 오는데,
     * 그때 받아서 꺼야 한다.
     */
    private static final Handler LINK = startLinkThread();

    private final Handler main = new Handler(Looper.getMainLooper());
    // 아래 넷은 LINK 스레드에서만 쓴다.
    private LinkSession session;
    private boolean usedBefore; // 설정이 바뀌어 새로 시작하기 전의 연결을 쓴 적이 있다
    private TrafficMeter meter = new TrafficMeter(); // 설정이 바뀌어 새로 시작해도 이어서 센다
    private int lastStartId;

    /** 저장된 설정으로 연결을 시작한다. 이미 돌고 있으면 바뀐 설정만 적용한다. */
    static void start(Context context) {
        context.startForegroundService(command(context, ACTION_START));
    }

    static void stop(Context context) {
        context.startService(command(context, ACTION_STOP));
    }

    private static Intent command(Context context, String action) {
        return new Intent(context, LinkService.class).setAction(action);
    }

    private static Handler startLinkThread() {
        HandlerThread thread = new HandlerThread("link");
        thread.start();
        return new Handler(thread.getLooper());
    }

    @Override
    public void onCreate() {
        super.onCreate();
        NotificationManager notifications = getSystemService(NotificationManager.class);
        notifications.createNotificationChannel(new NotificationChannel(CHANNEL,
                getString(R.string.notification_channel), NotificationManager.IMPORTANCE_LOW));
        notifications.createNotificationChannel(new NotificationChannel(CHANNEL_OTHER_WIFI,
                getString(R.string.other_wifi_channel), NotificationManager.IMPORTANCE_HIGH));
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (ACTION_STOP.equals(intent.getAction())) {
            LINK.post(() -> {
                lastStartId = startId;
                stopBecause(null);
            });
        } else {
            LinkStatus current = StatusHub.current();
            startForeground(NOTIFICATION_ID, notification(current.running()
                            ? current : LinkStatus.STOPPED.withWifi(LinkStatus.Wifi.STARTING)),
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE);
            LinkSettings settings = new SettingsStore(this).load();
            LINK.post(() -> {
                lastStartId = startId;
                run(settings);
            });
        }
        return START_NOT_STICKY;
    }

    /**
     * 다른 VPN이 켜졌거나 사용자가 시스템 설정에서 VPN을 껐다. 어느 스레드에서든 불릴 수 있다.
     * 아직 아이폰을 찾기 전이면 잃은 것은 자리뿐이다. 빈 VPN도 빼앗겼으면 사용량이 조금 남을 수 있지만 연결에는 지장이
     * 없다. 자리를 되찾을지는 세션이 정한다.
     */
    @Override
    public void onRevoke() {
        LINK.post(() -> {
            if (session != null && session.hasVpn()) {
                stopBecause(Problem.VPN_TAKEN_OVER);
            }
        });
    }

    @Override
    public void onDestroy() {
        LINK.post(() -> {
            if (session != null) {
                stopBecause(null);
            }
        });
        super.onDestroy();
    }

    private int loops;
    private boolean looping;
    private void loop() {
        if (++loops > 90) {
            android.util.Log.i("HiddenLink", "@@@ 끝");
            return;
        }
        LinkSettings settings = new SettingsStore(this).load();
        android.util.Log.i("HiddenLink", "@@ " + loops);
        if (session != null) {
            usedBefore |= session.wasUsed();
            session.close();
            meter.restart();
        }
        session = new LinkSession(this, LINK, settings, meter);
        session.start();
        LINK.postDelayed(this::loop, 4_000 + (loops % 5) * 300);
    }

    private void run(LinkSettings settings) {
        if (session != null && session.usesSameWifi(settings)) {
            session.apply(settings);
            return;
        }
        if (session != null) {
            usedBefore |= session.wasUsed();
            session.close();
            meter.restart();
        }
        session = new LinkSession(this, LINK, settings, meter);
        session.start();
    }

    /** LINK 스레드에서 부른다. 사용자가 끊었으면 problem은 null이다. */
    void stopBecause(Problem problem) {
        if (loops > 0 && loops <= 90) {
            android.util.Log.i("HiddenLink", "@@@ 실패 " + problem);
            session.close();
            session = null;
            return;
        }
        if (session != null) { // 끊기 버튼은 두 번 눌릴 수 있다. 이미 끝났으면 그때 알린 것을 그대로 둔다.
            LinkStatus stopped = LinkStatus.stoppedBy(problem);
            if ((usedBefore || session.wasUsed()) && TabNetworks.isWifiSwitchOn(this)) {
                stopped = stopped.withOtherWifi(LinkStatus.OtherWifi.LEFT_ON);
            }
            session.close();
            session = null;
            usedBefore = false;
            meter = new TrafficMeter();
            publish(stopped);
        }
        int startId = lastStartId;
        main.post(() -> {
            // 그사이 새 시작 명령이 들어왔으면 서비스를 끝내지 않는다.
            if (stopSelfResult(startId)) {
                stopForeground(STOP_FOREGROUND_REMOVE);
            }
        });
    }

    /** LINK 스레드에서 부른다. */
    void publish(LinkStatus status) {
        if (!looping && status.vpn()) {
            looping = true;
            LINK.postDelayed(this::loop, 45_000);
        }
        main.post(() -> {
            LinkStatus before = StatusHub.current();
            StatusHub.publish(status);
            NotificationManager notifications = getSystemService(NotificationManager.class);
            if (status.headline() != before.headline() && status.running()) {
                notifications.notify(NOTIFICATION_ID, notification(status));
            }
            if (status.otherWifi() != before.otherWifi()) {
                showOtherWifi(notifications, status);
            }
        });
    }

    private void showOtherWifi(NotificationManager notifications, LinkStatus status) {
        // 연결이 끝난 뒤의 안내는 앱의 화면이 열려 있으면 거기 나온 것으로 됐다.
        if (status.otherWifi() == LinkStatus.OtherWifi.NONE
                || !status.running() && StatusHub.isWatched()) {
            notifications.cancel(OTHER_WIFI_NOTIFICATION_ID);
        } else {
            notifications.notify(OTHER_WIFI_NOTIFICATION_ID, otherWifiNotification(status));
        }
    }

    /** 연결 중에는 소리를 내며 알리고, 끝난 뒤에는 끝났다는 말과 함께 조용히 띄운다. */
    private Notification otherWifiNotification(LinkStatus status) {
        boolean running = status.running();
        Advice advice = Advice.of(status.otherWifi());
        int title = running ? advice.title()
                : status.problem() == null ? R.string.link_ended : Advice.of(status).title();
        String guide = getString(advice.guide());
        return new Notification.Builder(this, running ? CHANNEL_OTHER_WIFI : CHANNEL)
                .setSmallIcon(R.drawable.ic_link)
                .setContentTitle(getString(title))
                .setContentText(guide)
                .setStyle(new Notification.BigTextStyle().bigText(guide))
                .setContentIntent(PendingIntent.getActivity(this, 1,
                        new Intent(Settings.ACTION_WIFI_SETTINGS), PendingIntent.FLAG_IMMUTABLE))
                .setAutoCancel(!running)
                .setCategory(Notification.CATEGORY_STATUS)
                .build();
    }

    private Notification notification(LinkStatus status) {
        Advice advice = Advice.of(status);
        String guide = getString(advice.guide());
        PendingIntent open = PendingIntent.getActivity(this, 0,
                MainActivity.opening(this), PendingIntent.FLAG_IMMUTABLE);
        PendingIntent stop = PendingIntent.getService(this, 0,
                command(this, ACTION_STOP), PendingIntent.FLAG_IMMUTABLE);
        Notification.Builder builder = new Notification.Builder(this, CHANNEL)
                .setSmallIcon(R.drawable.ic_link)
                .setContentTitle(getString(advice.title()))
                .setContentText(guide)
                .setStyle(new Notification.BigTextStyle().bigText(guide))
                .setContentIntent(open)
                .addAction(new Notification.Action.Builder(null, getString(R.string.stop), stop)
                        .build())
                .setCategory(Notification.CATEGORY_SERVICE)
                .setOngoing(true)
                .setShowWhen(false);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE);
        }
        return builder.build();
    }
}
