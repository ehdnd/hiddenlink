package app.hiddenlink.lab;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothManager;
import android.content.Context;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.TrafficStats;
import android.net.wifi.WifiManager;

import java.io.IOException;
import java.net.NetworkInterface;
import java.util.Locale;

/**
 * 공유 창을 띄우거나 받기 상태로 두면 생기는 에어드롭의 통로로 아이폰 앱이 들어오게 해서 속도를 잰다. 그다음 창을 닫거나
 * 아이폰의 화면을 끈 뒤에도 이어지는지 본다.
 */
final class WindowTest {
    private static final int HOLD_SECONDS = 90;
    /** 이보다 느리게 들어오면 파일이 아니라 서로를 찾는 신호로 본다. */
    private static final long FILE_BYTES_PER_SECOND = 40_000;

    private final Context context;
    private final Page page;
    private final Report report;
    private final Shell shell;

    private Link link;
    private Phone phone; // 끊겨 있으면 null
    private Burst burst;
    private SpeedTest speed;

    WindowTest(Context context, Page page, Report report, Shell shell) {
        this.context = context;
        this.page = page;
        this.report = report;
        this.shell = shell;
    }

    /** ① 보내기 창. */
    void sending() throws IOException, InterruptedException {
        report.title("보내기 창으로 재기");
        begin();
        SlowFile.begin();
        try {
            page.open(SlowFile.share());
            report.task("공유 창에서 Quick Share를 누른 뒤 그대로 두세요. 아이폰은 고르지 않습니다. 재는 데 1~2분 걸립니다.");
            enter(180);
            speed.full();
            if (page.comeBack()) {
                report.add("앱이 스스로 공유 창을 치움");
                report.task("이대로 기다려 주세요. 공유 창 없이도 이어지는지 보는 중입니다.");
            } else {
                report.task("공유 창을 닫고 이 화면으로 돌아와 주세요. 그 뒤에도 이어지는지 봅니다.");
            }
            hold("공유 창을 닫은 뒤", HOLD_SECONDS);
            report.task("아이폰의 옆 버튼을 눌러 화면을 꺼 주세요. 소리가 다시 날 때까지 그대로 둡니다.");
            hold("아이폰 화면을 끄라고 한 뒤", HOLD_SECONDS);
        } finally {
            SlowFile.end();
            end();
        }
    }

    /** ② 받기 상태. */
    void receiving() throws IOException, InterruptedException {
        report.title("받기 상태로 재기");
        begin();
        try {
            report.task("화면 위를 쓸어내려 Quick Share를 길게 누르고, 나와 공유할 수 있는 사람을 ‘모든 사람’으로 바꾼 뒤 이 화면으로 돌아오세요.");
            Phone early = link.next(60_000);
            if (early == null) {
                report.add("60초 동안: " + link.whatIsMissing());
            } else {
                adopt(early);
                speed.full();
            }
            report.task("이제 아이폰에서 100MB가 넘는 동영상을 AirDrop으로 이 탭에 보내고, 탭에서 받아 주세요. 보낸 뒤 아이폰은 히든링크의 실험 화면으로 돌아옵니다.");
            watchFile();
        } finally {
            end();
        }
    }

    private void begin() throws IOException {
        String obstacle = obstacle();
        if (obstacle != null) {
            throw new IOException(obstacle);
        }
        link = new Link(context, report, shell);
    }

    private void end() throws IOException {
        leave();
        link.close();
    }

    /** 시작하기 전에 고쳐야 하는 것. 없으면 null */
    private String obstacle() {
        BluetoothAdapter bluetooth = context.getSystemService(BluetoothManager.class).getAdapter();
        if (!context.getSystemService(WifiManager.class).isWifiEnabled() || bluetooth == null || !bluetooth.isEnabled()) {
            return "탭의 Wi-Fi와 블루투스를 켜고 다시 눌러 주세요";
        }
        ConnectivityManager connectivity = context.getSystemService(ConnectivityManager.class);
        for (Network network : connectivity.getAllNetworks()) {
            NetworkCapabilities can = connectivity.getNetworkCapabilities(network);
            if (can != null && can.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
                return "탭에서 히든링크나 다른 VPN의 연결을 끊고 다시 눌러 주세요";
            }
        }
        return null;
    }

    private void enter(int seconds) throws IOException, InterruptedException {
        Phone found = link.next(seconds * 1000L);
        if (found == null) {
            throw new IOException(link.whatIsMissing());
        }
        adopt(found);
    }

    private void adopt(Phone found) throws IOException {
        leave();
        phone = found;
        burst = new Burst(NetworkInterface.getByName(found.place));
        SpeedTest next = new SpeedTest(found, link, report, burst);
        if (speed != null) {
            next.learnFrom(speed);
        }
        speed = next;
    }

    private void leave() {
        if (phone != null) {
            phone.close();
            burst.close();
            phone = null;
        }
    }

    /** 1초마다 말을 걸어 이어져 있는지 보고, 가운데쯤 한 번 속도를 잰다. */
    private void hold(String when, int seconds) throws InterruptedException {
        long start = System.nanoTime();
        long answered = start; // 마지막으로 답을 들은 때
        double quiet = 0;
        int asked = 0;
        int good = 0;
        boolean measured = false;
        for (double passed = 0; passed < seconds; passed = since(start)) {
            try {
                Phone found = link.next(phone == null ? 1_000 : 0);
                if (found != null) {
                    adopt(found);
                }
                if (phone == null) {
                    continue;
                }
                asked++;
                phone.meter.times(1);
                good++;
                quiet = Math.max(quiet, since(answered));
                answered = System.nanoTime();
                if (!measured && passed > seconds / 2.0) {
                    measured = true;
                    report.add("  " + Math.round(passed) + "초째: " + speed.brief());
                    answered = System.nanoTime();
                }
            } catch (IOException e) {
                report.add("  " + Math.round(since(start)) + "초째 끊김: " + e.getMessage());
                leave();
            }
            Thread.sleep(1_000);
        }
        quiet = Math.max(quiet, since(answered));
        report.add(String.format(Locale.ROOT, "%s %d초 동안: %d번 물어 %d번 답함, 답이 없던 가장 긴 시간 %.1f초, 통로는 %s", when, seconds,
                asked, good, quiet, link.isUp() ? "아직 있음" : "사라짐"));
    }

    private static double since(long time) {
        return (System.nanoTime() - time) / 1e9;
    }

    /** 아이폰이 AirDrop으로 보내는 파일이 통로로 얼마나 빨리 들어오는지. 애플의 앱이 보낼 때와 견주어 보려는 것이다. */
    private void watchFile() throws IOException, InterruptedException {
        long start = System.nanoTime();
        long quietSince = 0;
        long bytes = 0;
        long most = 0;
        double busy = 0;
        String name = null;
        long last = 0;
        long lastTime = start;
        while (since(start) < 300) {
            Phone found = link.next(1_000);
            if (found != null) {
                adopt(found);
                report.add("  " + safeBrief());
                lastTime = System.nanoTime();
                last = name == null ? 0 : TrafficStats.getRxBytes(name);
                continue;
            }
            String now = link.newest();
            if (now == null) {
                name = null;
                continue;
            }
            long total = TrafficStats.getRxBytes(now);
            double seconds = since(lastTime);
            lastTime = System.nanoTime();
            if (now.equals(name) && total >= last) {
                long perSecond = Math.round((total - last) / seconds);
                if (perSecond > FILE_BYTES_PER_SECOND) {
                    bytes += total - last;
                    busy += seconds;
                    most = Math.max(most, perSecond);
                    quietSince = 0;
                    if (Math.round(busy) % 5 == 0) {
                        report.add("  들어오는 중: " + Meter.speed(perSecond));
                    }
                } else if (bytes > 0 && quietSince == 0) {
                    quietSince = System.nanoTime();
                }
            } else {
                report.add("  " + now + "으로 들어온 양을 셀 수 있음: " + (total != TrafficStats.UNSUPPORTED));
            }
            name = now;
            last = total;
            if (bytes > 1_000_000 && quietSince != 0 && since(quietSince) > 10) {
                break;
            }
        }
        report.add(bytes == 0 ? "통로로 들어온 파일이 없음. " + (link.isUp() ? "통로는 있음" : link.whatIsMissing())
                : String.format(Locale.ROOT, "통로로 들어온 파일: %.1fMB, %.0f초, 평균 %s, 가장 빠를 때 %s", bytes / 1e6, busy,
                Meter.speed(bytes / busy), Meter.speed(most)));
        if (phone != null) {
            report.add("파일이 끝난 뒤: " + safeBrief());
        }
    }

    private String safeBrief() throws InterruptedException {
        try {
            return speed.brief();
        } catch (IOException e) {
            leave();
            return "재다 끊김: " + e.getMessage();
        }
    }
}
