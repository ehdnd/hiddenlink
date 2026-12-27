package app.hiddenlink.lab;

import android.app.Activity;
import android.app.Instrumentation;
import android.app.UiAutomation;
import android.os.Bundle;

/** 화면 없이 시험 하나를 돌리고 기록을 그대로 내보낸다. */
public final class LabRunner extends Instrumentation {
    private String test;

    @Override
    public void onCreate(Bundle arguments) {
        test = arguments.getString("test", Lab.Test.BLUETOOTH.name());
        start();
    }

    @Override
    public void onStart() {
        Report report = new Report();
        report.listen(line -> {
            Bundle progress = new Bundle();
            progress.putString(REPORT_KEY_STREAMRESULT, line + "\n");
            sendStatus(0, progress);
        });
        Shell shell = new Shell(getUiAutomation(UiAutomation.FLAG_DONT_USE_ACCESSIBILITY));
        Lab.run(getTargetContext(), Lab.Test.valueOf(test), report, shell);
        finish(Activity.RESULT_OK, new Bundle());
    }
}
