package app.hiddenlink.tab;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.time.LocalTime;
import java.time.format.DateTimeFormatter;

/**
 * 에어드롭 통로를 시험한 기록. 앱이 끝나도 남도록 파일에 적는다. 사용자가 복사해 남에게 보내므로 주소, 이름, 코드, 접속한 곳은
 * 적지 않는다. 어느 스레드에서나 쓸 수 있다.
 */
final class TrialLog {
    static final int LIMIT_BYTES = 200_000;
    /** 넘쳐도 남기는 첫머리. 통로가 처음에 어떻게 열렸는지는 나중에 다시 알아낼 수 없다. */
    static final int HEAD_BYTES = 20_000;

    private static final DateTimeFormatter CLOCK = DateTimeFormatter.ofPattern("HH:mm:ss.S");
    private static final String IPV4 = "\\d{1,3}(\\.\\d{1,3}){3}";
    private static final String IPV6 = "([0-9a-fA-F]{0,4}:){2,}[0-9a-fA-F:.]*(%\\w+)?";

    private final Path file;

    TrialLog(Path folder) {
        file = folder.resolve("trial.txt");
    }

    void add(String line) {
        byte[] entry = (LocalTime.now().format(CLOCK) + " " + line + "\n")
                .getBytes(StandardCharsets.UTF_8);
        synchronized (TrialLog.class) {
            try {
                if (Files.exists(file) && Files.size(file) + entry.length > LIMIT_BYTES) {
                    dropMiddle();
                }
                Files.write(file, entry, StandardOpenOption.CREATE, StandardOpenOption.APPEND);
            } catch (IOException e) {
                // 기록할 자리가 없어도 연결은 이어져야 한다.
            }
        }
    }

    String read() {
        synchronized (TrialLog.class) {
            try {
                return Files.exists(file)
                        ? new String(Files.readAllBytes(file), StandardCharsets.UTF_8) : "";
            } catch (IOException e) {
                return e.toString();
            }
        }
    }

    boolean exists() {
        synchronized (TrialLog.class) {
            return Files.exists(file);
        }
    }

    private void dropMiddle() throws IOException {
        byte[] all = Files.readAllBytes(file);
        int head = afterLine(all, HEAD_BYTES);
        int tail = afterLine(all, all.length / 2);
        ByteArrayOutputStream kept = new ByteArrayOutputStream();
        kept.write(all, 0, head);
        kept.write("…… 기록이 길어져 가운데를 지움\n".getBytes(StandardCharsets.UTF_8));
        kept.write(all, tail, all.length - tail);
        Files.write(file, kept.toByteArray());
    }

    /** from이 들어 있는 줄이 끝난 바로 다음 자리. */
    private static int afterLine(byte[] all, int from) {
        while (from < all.length && all[from - 1] != '\n') {
            from++;
        }
        return from;
    }

    /** 엔진이 전하는 오류에는 통로의 주소가 들어 있을 수 있다. */
    static String withoutAddresses(String text) {
        return text.replaceAll(IPV6, "(주소)").replaceAll(IPV4, "(주소)");
    }
}
