package app.hiddenlink.lab;

import android.content.Context;
import android.content.Intent;

/** 시험들. 하나가 실패해도 다음 것을 한다. */
final class Lab {
    enum Test {
        BLUETOOTH(R.string.bluetooth, R.string.bluetooth_steps),
        AIRDROP(R.string.airdrop, R.string.airdrop_steps),
        TETHER(R.string.tether, R.string.tether_steps),
        AWARE(R.string.aware, R.string.aware_steps),
        HOLD(R.string.hold, R.string.hold_steps);

        final int title;
        final int steps;

        Test(int title, int steps) {
            this.title = title;
            this.steps = steps;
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
        switch (test) {
            case BLUETOOTH -> {
                BleTest bluetooth = new BleTest(context, report);
                attempt(report, bluetooth::tabletAdvertises);
                attempt(report, bluetooth::phoneAdvertises);
                attempt(report, bluetooth::both);
            }
            case AIRDROP -> attempt(report, new AirDropTest(context, report, shell)::run);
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
