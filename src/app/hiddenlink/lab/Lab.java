package app.hiddenlink.lab;

import android.content.Context;

/** 시험들. */
final class Lab {
    enum Test {
        SENDING(R.string.sending, R.string.sending_steps, R.string.next),
        RECEIVING(R.string.receiving, R.string.receiving_steps, R.string.done);

        final int title;
        final int steps;
        /** 잘 끝난 뒤에 할 일. */
        final int after;

        Test(int title, int steps, int after) {
            this.title = title;
            this.steps = steps;
            this.after = after;
        }
    }

    interface Step {
        void run() throws Exception;
    }

    private Lab() {
    }

    /**
     * @param holdSeconds 창을 닫거나 아이폰의 화면을 끈 뒤에 지켜볼 시간
     * @param shell       adb로 시작했을 때만 있다.
     */
    static void run(Context context, Page page, Test test, int holdSeconds, Report report, Shell shell) {
        if (report.isEmpty()) {
            DeviceInfo.write(context, report);
        }
        try {
            LabService.begin(context);
            WindowTest work = new WindowTest(context, page, holdSeconds, report, shell);
            switch (test) {
                case SENDING -> work.sending();
                case RECEIVING -> work.receiving();
            }
            report.task(context.getString(test.after));
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (Exception e) {
            report.task(context.getString(R.string.again, e.getMessage() == null ? e.toString() : e.getMessage()));
        } finally {
            LabService.end(context);
        }
    }
}
