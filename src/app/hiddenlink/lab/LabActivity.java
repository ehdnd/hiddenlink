package app.hiddenlink.lab;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Intent;
import android.graphics.Typeface;
import android.media.AudioManager;
import android.media.ToneGenerator;
import android.os.Bundle;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import java.io.IOException;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** 에어드롭의 통로를 실제 기기에서 재 보는 화면. 맨 위에 지금 할 일이, 그 아래에 단추와 기록이 있다. */
public final class LabActivity extends Activity implements Page {
    private static final int COME_BACK_MS = 4_000;
    private static final int HOLD_SECONDS = 90;

    private final ExecutorService worker = Executors.newSingleThreadExecutor();
    private final Report report = new Report();
    private final List<Button> starters = new ArrayList<>();
    private TextView task;
    private TextView log;
    private ScrollView scroll;
    private ToneGenerator sound;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        int space = Math.round(16 * getResources().getDisplayMetrics().density);
        task = text(getString(R.string.intro), 20);
        task.setPadding(space, space, space, space);
        LinearLayout page = new LinearLayout(this);
        page.setOrientation(LinearLayout.VERTICAL);
        page.setPadding(space, 0, space, space);
        for (Lab.Test test : Lab.Test.values()) {
            Button button = button(test.title, () -> new AlertDialog.Builder(this).setTitle(test.title).setMessage(test.steps)
                    .setPositiveButton(R.string.start, (dialog, which) -> start(test))
                    .setNegativeButton(R.string.cancel, null).show());
            starters.add(button);
            page.addView(button);
        }
        page.addView(button(R.string.copy, () -> {
            getSystemService(ClipboardManager.class).setPrimaryClip(ClipData.newPlainText("HiddenLink", report.toString()));
            Toast.makeText(this, R.string.copied, Toast.LENGTH_SHORT).show();
        }));
        try {
            report.keepIn(getFilesDir().toPath().resolve("report2.txt"));
        } catch (IOException e) {
            report.add("전 기록을 읽지 못함: " + e.getMessage());
        }
        log = text(report.toString(), 13);
        log.setTypeface(Typeface.MONOSPACE);
        log.setTextIsSelectable(true);
        page.addView(log);
        scroll = new ScrollView(this);
        scroll.addView(page);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setFitsSystemWindows(true);
        root.addView(task);
        root.addView(scroll);
        setContentView(root);
        sound = new ToneGenerator(AudioManager.STREAM_ALARM, 80);
        report.listen(line -> runOnUiThread(() -> {
            log.append(line + "\n");
            scroll.post(() -> scroll.fullScroll(ScrollView.FOCUS_DOWN));
        }), (now, isLoud) -> runOnUiThread(() -> {
            task.setText(now);
            if (isLoud) {
                sound.startTone(ToneGenerator.TONE_PROP_BEEP2, 600);
            }
        }));
    }

    @Override
    protected void onDestroy() {
        worker.shutdownNow();
        sound.release();
        super.onDestroy();
    }

    @Override
    public void open(Intent window) {
        runOnUiThread(() -> startActivity(window));
    }

    @Override
    public boolean comeBack() throws InterruptedException {
        runOnUiThread(() -> startActivity(new Intent(this, LabActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP | Intent.FLAG_ACTIVITY_SINGLE_TOP)));
        return inFront(COME_BACK_MS);
    }

    @Override
    public boolean inFront(long ms) throws InterruptedException {
        for (long waited = 0; waited < ms; waited += 100) {
            Thread.sleep(100);
            if (hasWindowFocus()) {
                return true;
            }
        }
        return false;
    }

    private TextView text(String value, int size) {
        TextView view = new TextView(this);
        view.setText(value);
        view.setTextSize(size);
        return view;
    }

    private Button button(int title, Runnable action) {
        Button button = new Button(this);
        button.setText(title);
        button.setAllCaps(false);
        button.setOnClickListener(view -> action.run());
        return button;
    }

    private void start(Lab.Test test) {
        starters.forEach(button -> button.setEnabled(false));
        worker.execute(() -> {
            Lab.run(this, this, test, getIntent().getIntExtra("hold", HOLD_SECONDS), report, null);
            runOnUiThread(() -> {
                starters.forEach(button -> button.setEnabled(true));
                scroll.post(() -> scroll.fullScroll(ScrollView.FOCUS_UP)); // 이어서 누를 단추는 위에 있다.
            });
        });
    }
}
