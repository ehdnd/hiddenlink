package app.hiddenlink.lab;

import android.content.Context;

/** 시험들. 하나가 실패해도 다음 것을 한다. */
final class Lab {
    enum Test {
        AIRDROP(R.string.airdrop, R.string.airdrop_steps),
        BLUETOOTH(R.string.bluetooth, R.string.bluetooth_steps),
        TETHER, AWARE, HOLD; // 화면에 없고 adb로만 시작한다.

        final int title; // 화면에 없으면 0
        final int steps;

        Test() {
            this(0, 0);
        }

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
        attempt(report, () -> LabService.begin(context));
        switch (test) {
            case BLUETOOTH -> {
                BleTest bluetooth = new BleTest(context, report);
                if (attempt(report, bluetooth::checkIsOn)) {
                    twice(report, bluetooth::tabletAdvertises);
                    twice(report, bluetooth::phoneAdvertises);
                }
            }
            case AIRDROP -> attempt(report, new AirDropTest(context, report, shell)::run);
            case TETHER -> attempt(report, new TetherTest(context, report)::run);
            case AWARE -> attempt(report, new AwareTest(context, report)::run);
            case HOLD -> attempt(report, new BleTest(context, report)::hold);
        }
        LabService.end(context);
        report.title("이 시험 끝. 다 마치면 위의 ‘결과 복사하기’와 아이폰의 ‘기록 복사하기’로 두 기록을 모두 보내 주세요");
    }

    /** 무선 연결은 가끔 까닭 없이 실패한다. */
    private static void twice(Report report, Step step) {
        if (!attempt(report, step) && !Thread.currentThread().isInterrupted()) {
            report.add("한 번 더 해 봄");
            attempt(report, step);
        }
    }

    private static boolean attempt(Report report, Step step) {
        try {
            step.run();
            return true;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (Exception e) {
            report.add("안 됨: " + (e.getMessage() == null ? e.toString() : e.getMessage()));
        }
        return false;
    }
}
