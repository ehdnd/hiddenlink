package app.hiddenlink.tab;

import android.app.usage.NetworkStats;
import android.app.usage.NetworkStatsManager;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.net.ConnectivityManager;
import android.net.TrafficStats;
import android.os.BatteryManager;
import android.os.Build;
import android.os.Handler;
import android.os.PowerManager;
import android.os.Process;
import android.os.SystemClock;

import java.time.LocalDate;

/**
 * 에어드롭 통로를 시험하는 동안 함께 적어 둘 탭의 사정: 화면, 스위치, 배터리, 오간 양, 사용량. 통로가 왜 끊기고 배터리와 사용량에
 * 어떻게 남는지는 실제로 써 봐야 안다. link 스레드에서만 쓴다.
 */
final class TrialWatch extends BroadcastReceiver {
    /** 통로를 여는 데 관계가 있는 앱들. 판이 바뀌면 되던 것이 안 될 수 있다. */
    private static final String[] APPS = {AirLink.MAKER, "com.google.android.gms",
            "com.samsung.android.app.sharelive"};
    private static final long MINUTE_MS = 60_000;
    private static final int USAGE_MINUTES = 5;
    private static final int BATTERY_MINUTES = 10;
    private static final long DAY_MS = 86_400_000;
    private static final long NAP_MS = 5_000; // 이보다 짧게 잠든 것은 적지 않는다
    private static final int OUTPUT_LINES = 30; // 엔진이 죽으면서 몇천 줄을 쏟을 때가 있다. 까닭은 맨 앞에 있다

    private final Context context;
    private final Handler link;
    private final TrialLog log;
    private final long startedAt = System.currentTimeMillis();
    private final long receivedBefore = TrafficStats.getUidRxBytes(Process.myUid());
    private final long sentBefore = TrafficStats.getUidTxBytes(Process.myUid());
    private final long wifiUsageBefore;
    private EngineProtocol.Event.State lastState;
    private boolean vpnOpen;
    private SpeedMeter speedMeter; // 엔진이 실행될 때마다 처음부터 센다
    private Traffic traffic = new Traffic();
    private int outputLines; // 엔진이 실행될 때마다 처음부터 센다
    private long asleepBefore = asleep();
    private int minutes;
    private String switches;

    TrialWatch(Context context, Handler link, TrialLog log) {
        this.context = context;
        this.link = link;
        this.log = log;
        wifiUsageBefore = wifiUsage();
        log.add("■ " + LocalDate.now() + " 시작. 히든링크 " + version(context.getPackageName())
                + ", Android " + Build.VERSION.RELEASE + " (API " + Build.VERSION.SDK_INT + ")");
        for (String app : APPS) {
            log.add(app + " " + version(app));
        }
        writeBattery();
        writeUsage();
        IntentFilter screen = new IntentFilter(Intent.ACTION_SCREEN_ON);
        screen.addAction(Intent.ACTION_SCREEN_OFF);
        context.registerReceiver(this, screen, null, link);
        link.postDelayed(this::everyMinute, this, MINUTE_MS);
    }

    /** @param problem 연결이 멈춘 이유. 사용자가 끊었으면 null이다. */
    void close(Problem problem) {
        context.unregisterReceiver(this);
        link.removeCallbacksAndMessages(this);
        if (vpnOpen) {
            log.add("VPN 닫힘");
        }
        writeTraffic();
        writeUsage();
        writeBattery();
        log.add("■ 끝" + (problem == null ? ""
                : ": " + context.getString(Advice.of(LinkStatus.stoppedBy(problem)).title())));
    }

    @Override
    public void onReceive(Context context, Intent intent) {
        log.add(Intent.ACTION_SCREEN_ON.equals(intent.getAction()) ? "탭 화면 켜짐" : "탭 화면 꺼짐");
    }

    void record(EngineProtocol.Event event) {
        if (event instanceof EngineProtocol.Event.Hello) {
            log.add("엔진 실행됨");
            lastState = null;
            speedMeter = new SpeedMeter();
        } else if (event instanceof EngineProtocol.Event.State state && !state.equals(lastState)) {
            lastState = state; // 응답 시간만 달라져도 같은 상태가 다시 온다.
            log.add("엔진 상태: " + state.phone().kind() + (state.phone().udp() ? ", UDP 됨" : "")
                    + (state.hint().isEmpty() ? ""
                    : ", " + TrialLog.withoutAddresses(state.hint())));
        } else if (event instanceof EngineProtocol.Event.Stats stats) {
            long now = SystemClock.elapsedRealtime();
            speedMeter.update(now, stats.up(), stats.down());
            traffic.add(speedMeter.current(now));
        } else if (event instanceof EngineProtocol.Event.Log entry) {
            log.add("엔진: " + TrialLog.withoutAddresses(entry.message()));
        }
    }

    void recordOutput(String line) {
        if (++outputLines <= OUTPUT_LINES) {
            log.add("엔진 출력: " + TrialLog.withoutAddresses(line));
        }
    }

    /** @param how 끝날 때 남긴 값이나, 실행하지 못한 까닭. */
    void recordEngineEnd(String how) {
        outputLines = 0;
        log.add("엔진 종료: " + TrialLog.withoutAddresses(how));
    }

    void recordVpn() {
        vpnOpen = true;
        log.add("VPN 열림");
    }

    /** 달라졌을 때만 적는다. */
    void checkSwitches(boolean onOtherWifi) {
        String now = "탭의 Wi-Fi " + (TabNetworks.isWifiSwitchOn(context) ? "켜짐" : "꺼짐")
                + (onOtherWifi ? "(다른 Wi-Fi에 연결됨)" : "")
                + ", 블루투스 " + (TabNetworks.isBluetoothSwitchOn(context) ? "켜짐" : "꺼짐");
        if (!now.equals(switches)) {
            switches = now;
            log.add(now);
        }
    }

    private void everyMinute() {
        link.postDelayed(this::everyMinute, this, MINUTE_MS);
        minutes++;
        writeTraffic();
        long asleep = asleep();
        if (asleep - asleepBefore > NAP_MS) {
            log.add("탭이 그사이 " + (asleep - asleepBefore) / 1_000 + "초 동안 잠들어 있었음");
        }
        asleepBefore = asleep;
        if (minutes % USAGE_MINUTES == 0) {
            writeUsage();
        }
        if (minutes % BATTERY_MINUTES == 0) {
            writeBattery();
        }
    }

    /** 화면이 꺼진 탭은 할 일이 없으면 잠들어서 이 앱도 함께 멈춘다. */
    private static long asleep() {
        return SystemClock.elapsedRealtime() - SystemClock.uptimeMillis();
    }

    private void writeTraffic() {
        if (!traffic.isEmpty()) {
            log.add("1분 동안 " + traffic);
            traffic = new Traffic();
        }
    }

    private void writeBattery() {
        BatteryManager battery = context.getSystemService(BatteryManager.class);
        log.add("배터리 " + battery.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY) + "%"
                + (battery.isCharging() ? ", 충전 중" : "")
                + (context.getSystemService(PowerManager.class).isPowerSaveMode() ? ", 절전 모드" : ""));
    }

    /** 통로로 오간 양이 탭의 Wi-Fi 사용량으로 적히는지 본다. */
    private void writeUsage() {
        long received = TrafficStats.getUidRxBytes(Process.myUid()) - receivedBefore;
        long sent = TrafficStats.getUidTxBytes(Process.myUid()) - sentBefore;
        long wifiUsage = wifiUsage();
        log.add("시작한 뒤로 이 앱이 받은 양 " + Traffic.megabytes(received)
                + ", 보낸 양 " + Traffic.megabytes(sent) + ", 그중 Wi-Fi 사용량으로 적힌 양 "
                + (wifiUsage < 0 ? "모름" : Traffic.megabytes(wifiUsage - wifiUsageBefore)));
    }

    /** 이 앱이 쓴 것으로 적힌 Wi-Fi 사용량. 알 수 없으면 -1 */
    @SuppressWarnings("deprecation") // 대신할 것은 시스템 앱만 쓸 수 있다
    private long wifiUsage() {
        NetworkStatsManager manager = context.getSystemService(NetworkStatsManager.class);
        // 몇 시간씩 묶어 적혀 있고, 다 들어가지 않는 묶음은 세지 않으므로 앞뒤로 넉넉하게 잡는다.
        try (NetworkStats found = manager.queryDetailsForUid(ConnectivityManager.TYPE_WIFI, null,
                startedAt - DAY_MS, System.currentTimeMillis() + DAY_MS, Process.myUid())) {
            long total = 0;
            NetworkStats.Bucket bucket = new NetworkStats.Bucket();
            while (found.hasNextBucket()) {
                found.getNextBucket(bucket);
                total += bucket.getRxBytes() + bucket.getTxBytes();
            }
            return total;
        } catch (RuntimeException e) {
            return -1;
        }
    }

    private String version(String app) {
        try {
            return context.getPackageManager().getPackageInfo(app, 0).versionName;
        } catch (PackageManager.NameNotFoundException e) {
            return "없음";
        }
    }
}
