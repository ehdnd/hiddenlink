package app.hiddenlink.lab;

import android.app.Activity;
import android.app.Instrumentation;
import android.app.UiAutomation;
import android.content.Intent;
import android.os.Bundle;

/** 화면 없이 시험 하나를 돌리고 기록을 그대로 내보낸다. */
public final class LabRunner extends Instrumentation {
    private String test;
    private int hold;

    @Override
    public void onCreate(Bundle arguments) {
        test = arguments.getString("test", Lab.Test.SENDING.name());
        hold = Integer.parseInt(arguments.getString("hold", "90"));
        start();
    }

    @Override
    public void onStart() {
        Report report = new Report();
        report.listen(line -> {
            Bundle progress = new Bundle();
            progress.putString(REPORT_KEY_STREAMRESULT, line + "\n");
            sendStatus(0, progress);
        }, (task, isLoud) -> { });
        Shell shell = new Shell(getUiAutomation(UiAutomation.FLAG_DONT_USE_ACCESSIBILITY));
        Page page = new Page() {
            @Override
            public void open(Intent window) {
                getTargetContext().startActivity(window.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
            }

            @Override
            public boolean comeBack() {
                return false;
            }

            @Override
            public boolean inFront(long ms) {
                return false;
            }
        };
        Lab.run(getTargetContext(), page, Lab.Test.valueOf(test), hold, report, shell);
        finish(Activity.RESULT_OK, new Bundle());
    }
}
