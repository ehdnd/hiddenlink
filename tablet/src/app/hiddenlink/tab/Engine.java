package app.hiddenlink.tab;

import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.os.Handler;
import android.os.ParcelFileDescriptor;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructTimeval;
import android.util.Log;

import org.json.JSONException;

import java.io.BufferedReader;
import java.io.FileDescriptor;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.util.UUID;
import java.util.concurrent.TimeUnit;

/** 엔진 프로세스 하나와 그 제어 소켓. 메서드는 모두 link 스레드에서만 부른다. */
final class Engine {
    /** 모두 link 스레드에서 불린다. */
    interface Listener {
        void onEngineEvent(Engine engine, EngineProtocol.Event event);

        /** 엔진이 메시지가 아니라 출력으로 남긴 말. 대개 죽으면서 적는 까닭이다. */
        void onEngineOutput(Engine engine, String line);

        void onEngineExit(Engine engine, int code);
    }

    private static final String TAG = "HiddenLink";
    private static final long CONNECT_TIMEOUT_MS = 10_000;
    private static final long EXIT_TIMEOUT_MS = 2_000;

    private final Handler link;
    private final Listener listener;
    private final LocalServerSocket server;
    private final Process process;
    private LocalSocket control; // 엔진이 접속하기 전에는 null

    Engine(String binary, Handler link, Listener listener) throws IOException {
        this.link = link;
        this.listener = listener;
        String name = "hiddenlink-" + UUID.randomUUID();
        server = new LocalServerSocket(name);
        try {
            process = new ProcessBuilder(binary, "-sock", name).redirectErrorStream(true).start();
        } catch (IOException e) {
            server.close();
            throw e;
        }
        new Thread(this::serveControl, "engine-control").start();
        new Thread(this::watchProcess, "engine-process").start();
    }

    /** 첫 이벤트(Hello)를 받은 뒤부터 부를 수 있다. */
    void send(String message) {
        try {
            write(message);
        } catch (IOException e) {
            Log.w(TAG, "엔진에 보내지 못함", e); // 엔진이 끝난 것이므로 곧 onEngineExit이 온다.
        }
    }

    /** 엔진에 tun의 사본을 준다. */
    void sendTun(ParcelFileDescriptor tun, int mtu) {
        try {
            control.setFileDescriptorsForSend(new FileDescriptor[] {tun.getFileDescriptor()});
            write(EngineProtocol.tun(mtu));
            control.setFileDescriptorsForSend(null); // 다음 메시지에 또 붙지 않게 한다.
        } catch (IOException e) {
            Log.w(TAG, "엔진에 tun을 넘기지 못함", e);
        }
    }

    /** 끝내라고 하고, 말을 듣지 않으면 강제로 끝낸다. */
    void stop() {
        if (control == null) {
            process.destroyForcibly();
            return;
        }
        send(EngineProtocol.quit());
        new Thread(this::awaitExit, "engine-quit").start();
    }

    /** 스스로 끝나기를 기다린다. 바로 죽이면 왜 끝났는지 적은 마지막 출력을 잃을 수 있다. */
    private void awaitExit() {
        try {
            if (!process.waitFor(EXIT_TIMEOUT_MS, TimeUnit.MILLISECONDS)) {
                process.destroyForcibly();
            }
        } catch (InterruptedException e) {
            process.destroyForcibly();
        }
    }

    /** 메시지 하나를 쓰기 한 번으로 보낸다. 디스크립터는 그 쓰기의 첫 바이트에 붙는다. */
    private void write(String message) throws IOException {
        control.getOutputStream().write((message + "\n").getBytes(StandardCharsets.UTF_8));
    }

    private void serveControl() {
        try (LocalSocket peer = acceptEngine();
             BufferedReader in = reader(peer.getInputStream())) {
            link.post(() -> control = peer);
            for (String line = in.readLine(); line != null; line = in.readLine()) {
                deliver(line);
            }
        } catch (IOException | ErrnoException e) {
            Log.w(TAG, "엔진 제어 연결이 끊김", e);
        }
        awaitExit(); // 제어 연결이 없는 엔진은 남겨 두지 않는다.
    }

    /** 같은 앱(같은 UID)의 접속 하나만 받고 더는 받지 않는다. */
    private LocalSocket acceptEngine() throws IOException, ErrnoException {
        try (server) {
            Os.setsockoptTimeval(server.getFileDescriptor(), OsConstants.SOL_SOCKET,
                    OsConstants.SO_RCVTIMEO, StructTimeval.fromMillis(CONNECT_TIMEOUT_MS));
            while (true) {
                LocalSocket peer = server.accept();
                if (peer.getPeerCredentials().getUid() == android.os.Process.myUid()) {
                    return peer;
                }
                peer.close();
            }
        }
    }

    private void deliver(String line) {
        try {
            EngineProtocol.Event event = EngineProtocol.parse(line);
            link.post(() -> listener.onEngineEvent(this, event));
        } catch (JSONException e) {
            Log.w(TAG, "엔진 메시지를 읽지 못함", e);
        }
    }

    /** 출력을 계속 비워 엔진이 쓰기에서 멈추지 않게 하고, 프로세스가 끝나면 알린다. */
    private void watchProcess() {
        try (BufferedReader output = reader(process.getInputStream())) {
            for (String line = output.readLine(); line != null; line = output.readLine()) {
                Log.w(TAG, "엔진 출력: " + line);
                String said = line;
                link.post(() -> listener.onEngineOutput(this, said));
            }
        } catch (IOException e) {
            Log.w(TAG, "엔진 출력이 닫힘: " + e.getMessage()); // 강제로 끝내면 읽던 출력이 닫힌다.
        }
        int code = -1;
        try {
            code = process.waitFor();
            Log.i(TAG, "엔진 종료: " + code);
        } catch (InterruptedException e) {
            Log.w(TAG, "엔진 종료를 기다리다 중단됨", e);
        }
        int last = code;
        link.post(() -> listener.onEngineExit(this, last));
    }

    private static BufferedReader reader(InputStream in) {
        return new BufferedReader(new InputStreamReader(in, StandardCharsets.UTF_8));
    }
}
