package app.hiddenlink.lab;

import android.content.Context;

/** 시험들. 하나가 실패해도 다음 것을 한다. */
final class Lab {
    enum Test {
        BLUETOOTH("① 블루투스로 바로 잇기 (3분쯤)"),
        AIRDROP("② 에어드롭 통로 엿보기 (2분)"),
        TETHER("③ 아이폰의 블루투스 테더링으로 잇기"),
        AWARE("④ Wi-Fi Aware 확인하기 (2분)"),
        HOLD("⑤ 아이폰 화면을 꺼도 이어지는지 보기 (30분)");

        final String title;

        Test(String title) {
            this.title = title;
        }
    }

    private interface Step {
        void run() throws Exception;
    }

    private Lab() {
    }

    static void run(Context context, Test test, Report report) {
        if (report.isEmpty()) {
            attempt(report, () -> DeviceInfo.write(context, report));
        }
        switch (test) {
            case BLUETOOTH -> {
                BleTest bluetooth = new BleTest(context, report);
                attempt(report, bluetooth::tabletAdvertises);
                attempt(report, bluetooth::phoneAdvertises);
            }
            case AIRDROP -> attempt(report, new AirDropTest(context, report)::watch);
            case TETHER -> attempt(report, new TetherTest(context, report)::run);
            case AWARE -> attempt(report, new AwareTest(context, report)::run);
            case HOLD -> attempt(report, new BleTest(context, report)::hold);
        }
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
