package app.hiddenlink.lab;

import android.content.Context;

/** 시험들. */
final class Lab {
    enum Test {
        SENDING(R.string.sending, R.string.sending_steps),
        RECEIVING(R.string.receiving, R.string.receiving_steps);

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
    static void run(Context context, Page page, Test test, Report report, Shell shell) {
        if (report.isEmpty()) {
            DeviceInfo.write(context, report);
        }
        try {
            LabService.begin(context);
            WindowTest work = new WindowTest(context, page, report, shell);
            switch (test) {
                case SENDING -> work.sending();
                case RECEIVING -> work.receiving();
            }
            report.task(context.getString(R.string.done));
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (Exception e) {
            report.task("끝까지 하지 못했습니다: " + (e.getMessage() == null ? e.toString() : e.getMessage()) + "\n" + context.getString(R.string.done));
        } finally {
            LabService.end(context);
        }
    }
}
