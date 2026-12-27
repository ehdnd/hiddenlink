package app.hiddenlink.lab;

import android.content.Context;
import android.content.Intent;

/** 시험들. 하나가 실패해도 다음 것을 한다. */
final class Lab {
    enum Test {
        BLUETOOTH("① 블루투스로 바로 잇기 (3분쯤)"),
        AIRDROP("② 에어드롭 통로로 잇기 (3분 30초)"),
        TETHER("③ 블루투스 테더링으로 잇기"),
        AWARE("④ Wi-Fi Aware 확인하기 (2분)"),
        HOLD("⑤ 아이폰 화면을 꺼도 이어지는지 보기 (30분)");

        final String title;

        Test(String title) {
            this.title = title;
        }
    }

    interface Step {
        void run() throws Exception;
    }

    private Lab() {
    }

    /** @param shell adb로 시작했을 때만 있다. */
    static void run(Context context, Test test, Report report, Shell shell) {
        if (report.isEmpty()) {
            attempt(report, () -> DeviceInfo.write(context, report));
        }
        Intent service = new Intent(context, LabService.class);
        attempt(report, () -> context.startForegroundService(service));
        run(context, test, report, shell, service);
    }

    private static void run(Context context, Test test, Report report, Shell shell, Intent service) {
        switch (test) {
            case BLUETOOTH -> {
                BleTest bluetooth = new BleTest(context, report);
                attempt(report, bluetooth::tabletAdvertises);
                attempt(report, bluetooth::phoneAdvertises);
            }
            case AIRDROP -> attempt(report, () -> {
                context.startActivity(SlowFile.share());
                new AirDropTest(context, report, shell).run();
            });
            case TETHER -> attempt(report, new TetherTest(context, report)::run);
            case AWARE -> attempt(report, new AwareTest(context, report)::run);
            case HOLD -> attempt(report, new BleTest(context, report)::hold);
        }
        context.stopService(service);
        report.title("끝. 위의 ‘결과 복사하기’를 눌러 보내 주세요");
    }

    private static void attempt(Report report, Step step) {
        try {
            step.run();
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (Exception e) {
            report.add("안 됨: " + (e.getMessage() == null ? e.toString() : e.getMessage()));
        }
    }
}
