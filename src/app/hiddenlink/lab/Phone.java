package app.hiddenlink.lab;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.Closeable;
import java.io.DataInputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.OutputStream;
import java.net.NetworkInterface;
import java.net.Socket;
import java.net.SocketTimeoutException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;

/** 아이폰 앱이 걸어 온 연결 하나. 여기로 시험을 시키고 답을 받는다. 규칙은 아이폰의 LabResponder와 맞춘다. */
final class Phone implements Closeable {
    private static final int GREETING_MS = 5_000;
    private static final int LONGEST_ANSWER = 64 * 1024;

    /** 연결이 들어온 통로의 이름. */
    final String place;
    /** 아이폰이 스스로 들어왔으면 0, 이 앱이 더 걸어 달라고 한 것이면 그때 준 번호. */
    final int tag;
    final String about;
    final Meter meter;

    private final Socket socket;
    private final DataInputStream in;
    private final OutputStream out;

    Phone(Socket socket) throws IOException {
        this.socket = socket;
        socket.setTcpNoDelay(true);
        socket.setSoTimeout(GREETING_MS);
        in = new DataInputStream(socket.getInputStream());
        out = socket.getOutputStream();
        NetworkInterface nif = NetworkInterface.getByInetAddress(socket.getLocalAddress());
        place = nif == null ? "모르는 곳" : nif.getName();
        JSONObject hello;
        try {
            hello = read();
        } catch (SocketTimeoutException e) {
            throw new IOException("아이폰 앱이 인사하지 않음. 전에 받은 1.6이면 이번에 받은 1.7로 바꿔 주세요");
        }
        tag = hello.optInt("tag");
        about = "앱 " + hello.optString("app") + ", iOS " + hello.optString("os") + ", 아이폰 시계 " + hello.optString("clock")
                + ", 아이폰의 Wi-Fi " + hello.optString("wifi");
        socket.setSoTimeout(0);
        meter = new Meter(in, out, 64 * 1024, socket);
    }

    /** 일을 시키고 답을 기다린다. */
    JSONObject ask(JSONObject order, int longestMs) throws IOException {
        byte[] text = order.toString().getBytes(StandardCharsets.UTF_8);
        out.write(ByteBuffer.allocate(5 + text.length).put((byte) 'J').putInt(text.length).put(text).array());
        out.flush();
        socket.setSoTimeout(longestMs);
        try {
            return read();
        } finally {
            socket.setSoTimeout(0);
        }
    }

    private JSONObject read() throws IOException {
        int kind = in.read();
        if (kind < 0) {
            throw new EOFException("아이폰이 연결을 닫음");
        }
        int length = kind == 'J' ? in.readInt() : -1;
        if (length < 0 || length > LONGEST_ANSWER) {
            throw new IOException("아이폰의 답이 약속과 다름");
        }
        byte[] text = new byte[length];
        in.readFully(text);
        try {
            return new JSONObject(new String(text, StandardCharsets.UTF_8));
        } catch (JSONException e) {
            throw new IOException("아이폰의 답을 읽지 못함", e);
        }
    }

    @Override
    public void close() {
        meter.close();
        try {
            socket.close();
        } catch (IOException e) {
            // 이미 닫힌 것이다.
        }
    }
}
