package app.hiddenlink.lab;

import android.app.Activity;
import android.app.Instrumentation;
import android.app.UiAutomation;
import android.net.TetheringManager;
import android.os.Bundle;

import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;

/**
 * 탭의 설정에 블루투스 테더링이 없을 때 adb 셸의 권한을 빌려 켠다.
 * adb shell am instrument -w app.hiddenlink.lab/.ShareRunner
 */
public final class ShareRunner extends Instrumentation {
    private static final int BLUETOOTH = 2; // TetheringManager.TETHERING_BLUETOOTH, 공개되지 않은 값

    @Override
    public void onCreate(Bundle arguments) {
        start();
    }

    @Override
    public void onStart() {
        String result;
        try {
            getUiAutomation(UiAutomation.FLAG_DONT_USE_ACCESSIBILITY)
                    .adoptShellPermissionIdentity("android.permission.TETHER_PRIVILEGED");
            LinkedBlockingQueue<String> answers = new LinkedBlockingQueue<>();
            getTargetContext().getSystemService(TetheringManager.class).startTethering(
                    new TetheringManager.TetheringRequest.Builder(BLUETOOTH).build(), Runnable::run,
                    new TetheringManager.StartTetheringCallback() {
                        @Override
                        public void onTetheringStarted() {
                            answers.add("블루투스 테더링을 켰습니다");
                        }

                        @Override
                        public void onTetheringFailed(int error) {
                            answers.add("블루투스 테더링을 켜지 못했습니다, 오류 " + error);
                        }
                    });
            result = answers.poll(20, TimeUnit.SECONDS);
        } catch (Exception e) {
            result = "블루투스 테더링을 켜지 못했습니다, " + e;
        }
        Bundle bundle = new Bundle();
        bundle.putString(REPORT_KEY_STREAMRESULT, (result == null ? "답이 없습니다" : result) + "\n");
        finish(Activity.RESULT_OK, bundle);
    }
}
