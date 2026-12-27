package app.hiddenlink.lab;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.pm.PackageManager;
import android.graphics.Typeface;
import android.os.Build;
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

/** 와이파이 목록에 나오지 않는 연결들을 실제 기기에서 재 보는 화면. */
public final class LabActivity extends Activity {
    private final ExecutorService worker = Executors.newSingleThreadExecutor();
    private final Report report = new Report();
    private final List<Button> starters = new ArrayList<>();
    private TextView log;
    private ScrollView scroll;
    private Lab.Test waiting; // 권한을 받으면 시작할 시험

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        LinearLayout page = new LinearLayout(this);
        page.setOrientation(LinearLayout.VERTICAL);
        int space = Math.round(16 * getResources().getDisplayMetrics().density);
        page.setPadding(space, space, space, space);
        page.setFitsSystemWindows(true);
        page.addView(text(getString(R.string.intro), 16));
        for (Lab.Test test : Lab.Test.values()) {
            if (test.title == 0) {
                continue;
            }
            Button button = new Button(this);
            button.setText(test.title);
            button.setAllCaps(false);
            button.setOnClickListener(view -> new AlertDialog.Builder(this).setTitle(test.title).setMessage(test.steps)
                    .setPositiveButton(R.string.start, (dialog, which) -> start(test))
                    .setNegativeButton(R.string.cancel, null).show());
            starters.add(button);
            page.addView(button);
        }
        Button copy = new Button(this);
        copy.setText(R.string.copy);
        copy.setAllCaps(false);
        copy.setOnClickListener(view -> {
            getSystemService(ClipboardManager.class).setPrimaryClip(ClipData.newPlainText("HiddenLink", report.toString()));
            Toast.makeText(this, R.string.copied, Toast.LENGTH_SHORT).show();
        });
        page.addView(copy);
        try {
            report.keepIn(getFilesDir().toPath().resolve("report.txt"));
        } catch (IOException e) {
            report.add("전 기록을 읽지 못함: " + e.getMessage());
        }
        log = text(report.toString(), 13);
        log.setTypeface(Typeface.MONOSPACE);
        log.setTextIsSelectable(true);
        page.addView(log);
        scroll = new ScrollView(this);
        scroll.addView(page);
        setContentView(scroll);
        report.listen(line -> runOnUiThread(() -> {
            log.append(line + "\n");
            scroll.post(() -> scroll.fullScroll(ScrollView.FOCUS_DOWN));
        }));
    }

    @Override
    protected void onDestroy() {
        worker.shutdownNow();
        super.onDestroy();
    }

    private TextView text(String value, int size) {
        TextView view = new TextView(this);
        view.setText(value);
        view.setTextSize(size);
        return view;
    }

    private void start(Lab.Test test) {
        String[] missing = missingPermissions();
        if (missing.length > 0) {
            waiting = test;
            requestPermissions(missing, 1);
            return;
        }
        starters.forEach(button -> button.setEnabled(false));
        worker.execute(() -> {
            Lab.run(this, test, report, null);
            runOnUiThread(() -> starters.forEach(button -> button.setEnabled(true)));
        });
    }

    private String[] missingPermissions() {
        List<String> missing = new ArrayList<>(List.of(Manifest.permission.BLUETOOTH_SCAN,
                Manifest.permission.BLUETOOTH_CONNECT, Manifest.permission.BLUETOOTH_ADVERTISE));
        if (Build.VERSION.SDK_INT >= 33) {
            missing.add(Manifest.permission.NEARBY_WIFI_DEVICES);
        }
        missing.removeIf(name -> checkSelfPermission(name) == PackageManager.PERMISSION_GRANTED);
        return missing.toArray(new String[0]);
    }

    @Override
    public void onRequestPermissionsResult(int code, String[] names, int[] results) {
        Lab.Test test = waiting;
        waiting = null;
        if (test != null && missingPermissions().length == 0) {
            start(test);
        } else {
            report.add(getString(R.string.needs_permission));
        }
    }
}
