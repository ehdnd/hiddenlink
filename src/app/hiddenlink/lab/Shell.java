package app.hiddenlink.lab;

import android.app.UiAutomation;
import android.os.ParcelFileDescriptor;

import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;

/** adb 셸의 권한으로 명령을 돌린다. adb로 시작한 시험에만 있다. */
final class Shell {
    private final UiAutomation automation;

    Shell(UiAutomation automation) {
        this.automation = automation;
    }

    String run(String script) throws IOException {
        ParcelFileDescriptor[] io = automation.executeShellCommandRw("sh");
        try (OutputStream in = new ParcelFileDescriptor.AutoCloseOutputStream(io[1])) {
            in.write((script + "\n").getBytes(StandardCharsets.UTF_8));
        }
        try (InputStream out = new ParcelFileDescriptor.AutoCloseInputStream(io[0])) {
            return new String(out.readAllBytes(), StandardCharsets.UTF_8).trim();
        }
    }
}
