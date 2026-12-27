package app.hiddenlink.lab;

import android.util.Log;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.time.LocalTime;
import java.time.format.DateTimeFormatter;
import java.util.function.BiConsumer;
import java.util.function.Consumer;

/** 시험 기록. 어느 스레드에서나 적을 수 있다. */
final class Report {
    /** 아이폰의 기록과 맞춰 볼 수 있게 시각을 적는다. */
    private static final DateTimeFormatter CLOCK = DateTimeFormatter.ofPattern("HH:mm:ss.S");

    private final StringBuilder text = new StringBuilder();
    private Path file;
    private volatile Consumer<String> listener = line -> { };
    private volatile BiConsumer<String, Boolean> tasks = (task, isLoud) -> { };

    /** @param newTasks 할 일과, 소리를 내서 사람을 부를지 */
    void listen(Consumer<String> newListener, BiConsumer<String, Boolean> newTasks) {
        listener = newListener;
        tasks = newTasks;
    }

    /** 사람이 지금 할 일. 화면 맨 위에 크게 보이고 소리가 난다. */
    void task(String task) {
        show(task, true);
    }

    /** 사람이 이미 화면을 보고 있거나 기다리기만 하면 될 때. 소리는 나지 않는다. */
    void quietTask(String task) {
        show(task, false);
    }

    private void show(String task, boolean isLoud) {
        add("▶ " + task);
        tasks.accept(task, isLoud);
    }

    /** 앱이 죽어도 남도록 파일에도 적는다. 전에 적어 둔 것이 있으면 이어서 쓴다. */
    void keepIn(Path path) throws IOException {
        synchronized (text) {
            if (Files.exists(path)) {
                text.append(new String(Files.readAllBytes(path), StandardCharsets.UTF_8)); // readString은 Android 16에 없다.
            }
            file = path;
        }
    }

    /** 이 기록은 사람이 복사해 남에게 보내므로 기기를 알아볼 수 있는 주소는 지운다. */
    void add(String text) {
        String line = hide(text);
        String entry = LocalTime.now().format(CLOCK) + " " + line;
        synchronized (this.text) {
            this.text.append(entry).append('\n');
            save(entry + "\n");
        }
        Log.i("HiddenLinkLab", line);
        listener.accept(entry);
    }

    private void save(String entry) {
        if (file == null) {
            return;
        }
        try {
            Files.write(file, entry.getBytes(StandardCharsets.UTF_8), StandardOpenOption.CREATE, StandardOpenOption.APPEND);
        } catch (IOException e) {
            Log.w("HiddenLinkLab", "기록을 파일에 적지 못함", e);
        }
    }

    static String hide(String text) {
        return text.replaceAll("\\b(?:[0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}\\b", "(주소)")
                .replaceAll("\\bfe80:[0-9a-fA-F:]*[1-9a-fA-F][0-9a-fA-F:]*", "fe80:(주소)")
                .replaceAll("\\b[23][0-9a-fA-F]{3}:[0-9a-fA-F:]+", "(주소)")
                .replaceAll("SSID: \"[^\"]*\"", "SSID: (이름)");
    }

    boolean isEmpty() {
        synchronized (text) {
            return text.length() == 0;
        }
    }

    void title(String line) {
        add("■ " + line);
    }

    @Override
    public String toString() {
        synchronized (text) {
            return text.toString();
        }
    }
}
