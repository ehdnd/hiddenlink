package app.hiddenlink.lab;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothManager;
import android.content.Context;
import android.content.Intent;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.TrafficStats;
import android.net.wifi.WifiManager;

import java.io.IOException;
import java.net.NetworkInterface;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Locale;

/**
 * 공유 창을 띄우거나 받기 상태로 두면 생기는 에어드롭의 통로로 아이폰 앱이 들어오게 해서 속도를 잰다. 그다음 창을 닫거나
 * 아이폰의 화면을 끈 뒤에도 이어지는지 본다.
 */
final class WindowTest {
    private static final int ENTER_SECONDS = 600;
    /** 이만큼 지나도 준비되지 않으면 무엇을 볼지 한 번 알려 준다. */
    private static final int HINT_SECONDS = 75;
    private static final int REOPEN_SECONDS = 8;
    private static final int RETURN_SECONDS = 60;
    private static final int WAKE_SECONDS = 30;
    private static final int FILE_WAIT_SECONDS = 300;
    /** 파일이 아주 느리면 끝까지 기다리지 않는다. */
    private static final int FILE_SECONDS = 120;
    private static final int QUIET_SECONDS = 8;

    private final Context context;
    private final Page page;
    private final int holdSeconds;
    private final Report report;
    private final Shell shell;

    private Link link;
    private Phone phone; // 끊겨 있으면 null
    private Burst burst;
    private SpeedTest speed;

    private interface Check {
        boolean isOk() throws IOException;
    }

    WindowTest(Context context, Page page, int holdSeconds, Report report, Shell shell) {
        this.context = context;
        this.page = page;
        this.holdSeconds = holdSeconds;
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
            report.quietTask("공유 창에서 Quick Share를 누른 뒤 그대로 두세요. 아이폰은 고르지 않습니다. 재는 데 1~2분 걸립니다.");
            enter(() -> true, SlowFile.share(), "공유 창에서 Quick Share를 눌러 주세요. 눌렀다면 아이폰의 AirDrop이 ‘모든 사람에 대해 10분 동안’인지 봐 주세요.");
            measure();
            if (page.comeBack()) {
                report.add("앱이 스스로 공유 창을 치움");
            } else {
                report.task("공유 창을 닫고 이 화면으로 돌아와 주세요.");
                report.add(page.inFront(180_000) ? "사람이 공유 창을 치움" : "공유 창이 아직 떠 있음. 아래 값은 창이 있을 때의 것임");
            }
            report.quietTask("이대로 기다려 주세요. 공유 창 없이도 이어지는지 보는 중입니다.");
            hold("공유 창을 닫은 뒤", holdSeconds);
            if (!link.isUp()) {
                page.open(SlowFile.share());
                report.task("공유 창에서 Quick Share를 한 번 더 누르고 그대로 두세요. 소리가 나면 아이폰의 옆 버튼을 눌러 화면을 끄고, 다음 소리가 날 때까지 기다립니다.");
                adoptIfAny(link.next(120_000));
            }
            screenOff();
        } finally {
            SlowFile.end();
            try {
                page.comeBack();
            } finally {
                end();
            }
        }
    }

    /** ② 받기 상태. */
    void receiving() throws IOException, InterruptedException {
        report.title("받기 상태로 재기");
        begin();
        try {
            String steps = "1. 탭: 화면 위를 쓸어내려 Quick Share를 길게 누르고, 나와 공유할 수 있는 사람을 ‘모든 사람’으로 바꾼 뒤 이 화면으로 돌아옵니다.\n"
                    + "2. 아이폰: 실험 화면의 ‘시험 파일 보내기’를 누르고 AirDrop을 눌러 둡니다. 이 탭이 보여도 아직 고르지 마세요.";
            report.quietTask(steps);
            enter(() -> speed.isSharing(), null, steps + "\n둘 다 했으면 탭에서 Quick Share 앱을 열어 ‘받기’ 화면을 띄워 두세요.");
            Thread.sleep(5_000); // AirDrop까지 누를 동안
            report.quietTask("재는 중입니다. 1~2분 동안 두 기기를 그대로 두세요. 아이폰에서 아직 이 탭을 고르지 마세요.");
            measure();
            report.task("이제 아이폰의 AirDrop 창에서 이 탭을 고르고, 탭에서 받기를 눌러 주세요.");
            boolean isOver = watchFile();
            report.task((isOver ? "" : "파일이 다 가지 않았어도 됩니다. 탭의 알림에서 받기를 취소하고 ") + "아이폰의 AirDrop 창을 닫아 주세요.");
            report.add(awaitClosedWindow() ? "아이폰의 AirDrop 창이 닫힘" : "아이폰의 AirDrop 창이 닫혔는지 모름");
            report.quietTask("이대로 기다려 주세요. AirDrop 창 없이도 이어지는지 보는 중입니다.");
            hold("아이폰의 AirDrop 창을 닫은 뒤", holdSeconds);
            if (link.isUp()) {
                screenOff();
            } else {
                report.add("통로가 없어 아이폰의 화면을 끄는 시험은 건너뜀");
            }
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
            return "탭의 Wi-Fi와 블루투스를 켜 주세요";
        }
        ConnectivityManager connectivity = context.getSystemService(ConnectivityManager.class);
        for (Network network : connectivity.getAllNetworks()) {
            NetworkCapabilities can = connectivity.getNetworkCapabilities(network);
            if (can != null && can.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
                return "탭에서 히든링크나 다른 VPN의 연결을 끊어 주세요";
            }
        }
        return null;
    }

    /**
     * 통로가 열리고 아이폰이 들어와 준비될 때까지 기다린다.
     *
     * @param window 통로를 여는 창. 사람이 그냥 닫아 버리면 다시 띄운다. 없으면 null
     * @param hint   오래 걸릴 때 사람에게 할 말
     */
    private void enter(Check ready, Intent window, String hint) throws IOException, InterruptedException {
        long start = System.nanoTime();
        long opened = start;
        boolean told = false;
        while (since(start) < ENTER_SECONDS) {
            adoptIfAny(link.next(1_000));
            if (isTrue(ready)) {
                return;
            }
            if (window != null && !link.isUp() && since(opened) > REOPEN_SECONDS && page.inFront(100)) {
                page.open(window);
                opened = System.nanoTime();
            }
            if (!told && since(start) > HINT_SECONDS) {
                told = true;
                report.task(link.isUp() && phone == null ? "통로는 열렸는데 아이폰이 들어오지 않습니다. 아이폰에서 히든링크의 실험 화면을 열어 주세요." : hint);
            }
        }
        throw new IOException(phone == null ? link.whatIsMissing() : "아이폰에서 ‘시험 파일 보내기’ 창이 열리지 않음");
    }

    private boolean isTrue(Check check) {
        try {
            return phone != null && check.isOk();
        } catch (IOException e) {
            report.add("  끊김: " + e.getMessage());
            leave();
            return false;
        }
    }

    private boolean awaitClosedWindow() throws InterruptedException {
        for (long start = System.nanoTime(); since(start) < RETURN_SECONDS && link.isUp(); ) {
            adoptIfAny(link.next(1_000));
            if (isTrue(() -> !speed.isSharing())) {
                return true;
            }
        }
        return false;
    }

    private void adopt(Phone found) throws IOException {
        leave();
        try {
            burst = new Burst(NetworkInterface.getByName(found.place));
        } catch (IOException e) {
            found.close();
            throw e;
        }
        phone = found;
        speed = new SpeedTest(found, link, report, burst, speed);
    }

    private void adoptIfAny(Phone found) {
        if (found == null) {
            return;
        }
        try {
            adopt(found);
        } catch (IOException e) {
            report.add("  들어온 아이폰을 받지 못함: " + e.getMessage());
        }
    }

    private void leave() {
        if (phone != null) {
            phone.close();
            burst.close();
            phone = null;
        }
    }

    /** 재다가 끊기면 아이폰이 다시 들어오기를 기다려 그다음 것부터 잰다. 끝내 다 못 재도 시험은 이어 간다. */
    private void measure() throws InterruptedException {
        while (phone != null) {
            try {
                speed.full();
                return;
            } catch (IOException e) {
                report.add("  재다 끊김: " + e.getMessage());
                leave();
                adoptIfAny(link.next(60_000));
            }
        }
        report.add("끝까지 재지 못함. " + (link.isUp() ? "통로는 있음" : link.whatIsMissing()));
    }

    /** 주머니에 넣었을 때처럼 아이폰의 화면을 끄고 본다. 끊겼다면 다시 켤 때 돌아오는지도 본다. */
    private void screenOff() throws InterruptedException {
        report.task("아이폰의 옆 버튼을 눌러 화면을 꺼 주세요. 소리가 다시 날 때까지 그대로 둡니다.");
        hold("아이폰 화면을 끄라고 한 뒤", holdSeconds);
        report.task("아이폰의 화면을 켜고 잠금을 풀어 주세요.");
        hold("아이폰 화면을 다시 켜라고 한 뒤", WAKE_SECONDS);
    }

    /** 1초마다 말을 걸어 이어져 있는지 보고, 가운데쯤 한 번 속도를 잰다. */
    private void hold(String when, int seconds) throws InterruptedException {
        long start = System.nanoTime();
        long answered = start; // 마지막으로 답을 들은 때
        double quiet = 0;
        int asked = 0;
        List<Double> trips = new ArrayList<>();
        boolean measured = false;
        String place = link.newest();
        long came = place == null ? 0 : TrafficStats.getRxBytes(place);
        for (double passed = 0; passed < seconds; passed = since(start)) {
            adoptIfAny(link.next(phone == null ? 1_000 : 0));
            if (phone == null) {
                continue;
            }
            try {
                asked++;
                trips.add(phone.meter.times(1)[0]);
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
        came = place == null || !place.equals(link.newest()) ? 0 : TrafficStats.getRxBytes(place) - came;
        report.add(String.format(Locale.ROOT, "%s %d초 동안: %d번 물어 %d번 답함, 답이 없던 가장 긴 시간 %.1f초, 통로는 %s, %.1fMB 들어옴%s", when,
                seconds, asked, trips.size(), quiet, link.isUp() ? "아직 있음" : "사라짐", came / 1e6, spread(trips)));
    }

    private static String spread(List<Double> times) {
        Collections.sort(times);
        return times.isEmpty() ? "" : String.format(Locale.ROOT, ", 1초씩 쉬었다가 왕복 %.1fms(%.1f~%.1f)", times.get(times.size() / 2),
                times.get(0), times.get(times.size() - 1));
    }

    private static double since(long time) {
        return (System.nanoTime() - time) / 1e9;
    }

    /**
     * 애플의 앱이 보내는 파일은 얼마나 빨리 들어오는지, 그동안 이 앱의 연결은 어떤지 견주어 본다.
     *
     * @return 파일이 다 들어왔으면 true
     */
    private boolean watchFile() throws InterruptedException {
        Inflow file = new Inflow();
        long asked = System.nanoTime();
        long begun = 0;
        boolean compared = false;
        while (begun == 0 ? since(asked) < FILE_WAIT_SECONDS : since(begun) < FILE_SECONDS && file.quietSeconds() < QUIET_SECONDS) {
            adoptIfAny(link.next(1_000));
            String name = link.newest();
            if (name == null) {
                continue;
            }
            file.look(name);
            if (begun == 0 && file.hasBegun()) {
                begun = System.nanoTime();
                report.quietTask("파일이 들어오고 있습니다. 다시 보내지 말고, 소리가 날 때까지 그대로 두세요.");
            }
            if (!compared && begun != 0 && since(begun) > 1) {
                compared = true;
                report.add("파일의 앞부분: " + file);
                report.add("파일이 들어오는 동안 이 앱은: " + safeBrief());
                file.skip(name);
            }
        }
        boolean isOver = begun != 0 && file.quietSeconds() >= QUIET_SECONDS;
        report.add(begun == 0 ? "파일이 들어오지 않음. " + (link.isUp() ? "통로는 있음" : link.whatIsMissing())
                : "통로로 들어온 파일: " + file + (isOver ? "" : ", 아직 들어오는 중"));
        report.add((begun == 0 ? "파일 없이" : isOver ? "파일이 끝난 뒤" : "파일이 아직 들어오는데") + " 이 앱은: " + safeBrief());
        return isOver;
    }

    private String safeBrief() throws InterruptedException {
        if (phone == null) {
            return "아이폰과 끊겨 있음";
        }
        try {
            return speed.brief();
        } catch (IOException e) {
            leave();
            return "재다 끊김: " + e.getMessage();
        }
    }
}
