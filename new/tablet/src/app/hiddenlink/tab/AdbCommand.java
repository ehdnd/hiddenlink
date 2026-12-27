package app.hiddenlink.tab;

import android.content.Context;
import android.util.Log;

import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.function.Consumer;

/** 엔진에 들어 있는 작은 adb로 이 탭의 무선 디버깅에 접속한다. 한 번에 하나씩, 메인 스레드에서 부른다. */
final class AdbCommand {
    enum Result {
        OK,
        /** 페어링 코드가 틀렸거나, 무선 디버깅이 이 앱을 모른다. */
        NOT_ACCEPTED,
        FAILED
    }

    private static final String TAG = "HiddenLink";
    private static final int EXIT_NOT_ACCEPTED = 3;

    private final Context context;
    private Process process; // 돌고 있는 명령. 없으면 null

    AdbCommand(Context context) {
        this.context = context;
    }

    /** 전에 페어링한 적이 있는가. 키는 처음 페어링할 때 만들어진다. */
    boolean hasKey() {
        return keyFile().exists();
    }

    void pair(int port, String code, Consumer<Result> onEnd) {
        run("adb-pair", port, code, onEnd);
    }

    /** 명령이 끝날 때까지 접속을 유지한다. */
    void shell(int port, String command, Consumer<Result> onEnd) {
        run("adb-shell", port, command, onEnd);
    }

    /** 돌고 있는 명령을 끝낸다. 결과는 알리지 않는다. */
    void cancel() {
        if (process != null) {
            process.destroy();
            process = null;
        }
    }

    private void run(String action, int port, String argument, Consumer<Result> onEnd) {
        cancel();
        Process started;
        try {
            started = new ProcessBuilder(context.getApplicationInfo().nativeLibraryDir + "/libhlengine.so",
                    action, keyFile().getPath(), String.valueOf(port), argument)
                    .redirectErrorStream(true).start();
        } catch (IOException e) {
            Log.e(TAG, action + "를 실행하지 못함", e);
            context.getMainExecutor().execute(() -> onEnd.accept(Result.FAILED));
            return;
        }
        process = started;
        new Thread(() -> {
            Result result = waitFor(started, action);
            context.getMainExecutor().execute(() -> {
                if (process == started) {
                    process = null;
                    onEnd.accept(result);
                }
            });
        }, action).start();
    }

    private static Result waitFor(Process process, String action) {
        try {
            String output = new String(process.getInputStream().readAllBytes(), StandardCharsets.UTF_8);
            int exit = process.waitFor();
            Log.i(TAG, action + " 종료 " + exit + ": " + output.strip());
            return switch (exit) {
                case 0 -> Result.OK;
                case EXIT_NOT_ACCEPTED -> Result.NOT_ACCEPTED;
                default -> Result.FAILED;
            };
        } catch (IOException | InterruptedException e) {
            Log.i(TAG, action + " 중단: " + e.getMessage()); // cancel()은 읽던 출력을 닫는다.
            return Result.FAILED;
        }
    }

    private File keyFile() {
        return new File(context.getNoBackupFilesDir(), "adb_key");
    }
}
