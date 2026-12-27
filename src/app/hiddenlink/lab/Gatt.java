package app.hiddenlink.lab;

import android.annotation.SuppressLint;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothGatt;
import android.bluetooth.BluetoothGattCallback;
import android.bluetooth.BluetoothGattCharacteristic;
import android.bluetooth.BluetoothGattService;
import android.bluetooth.BluetoothProfile;
import android.content.Context;

import java.io.Closeable;
import java.io.IOException;
import java.util.Locale;
import java.util.UUID;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;

/** 한 기기와의 GATT 연결. 콜백으로 오는 답을 기다렸다 돌려준다. */
@SuppressLint("MissingPermission") // 시험을 시작하기 전에 받는다.
@SuppressWarnings("deprecation")
final class Gatt extends BluetoothGattCallback implements Closeable {
    private record Answer(String kind, int status, Object value) {
    }

    private final Report report;
    private final LinkedBlockingQueue<Answer> answers = new LinkedBlockingQueue<>();
    private final long started = System.nanoTime();
    private final BluetoothGatt gatt;

    Gatt(Context context, BluetoothDevice device, Report report) throws IOException {
        this.report = report;
        gatt = device.connectGatt(context, false, this, BluetoothDevice.TRANSPORT_LE,
                BluetoothDevice.PHY_LE_1M_MASK | BluetoothDevice.PHY_LE_2M_MASK);
        if (gatt == null) {
            throw new IOException("GATT 연결을 시작하지 못함");
        }
    }

    void waitUntilConnected() throws IOException, InterruptedException {
        Answer answer = await("연결", 30);
        if (answer == null || answer.status != 0 || !Boolean.TRUE.equals(answer.value)) {
            throw new IOException("GATT로 연결하지 못함, " + (answer == null ? "30초 동안 답 없음" : "상태 " + answer.status));
        }
    }

    int readPsm(UUID service, UUID characteristic) throws IOException, InterruptedException {
        gatt.discoverServices();
        Answer found = await("서비스", 30);
        BluetoothGattService ours = found == null ? null : gatt.getService(service);
        BluetoothGattCharacteristic psm = ours == null ? null : ours.getCharacteristic(characteristic);
        if (psm == null) {
            throw new IOException("아이폰에 통로 번호가 없음, " + (found == null ? "답 없음" : "상태 " + found.status));
        }
        gatt.readCharacteristic(psm);
        Answer value = await("값", 30);
        if (value == null || value.status != 0 || !(value.value instanceof byte[] bytes) || bytes.length != 2) {
            throw new IOException("통로 번호를 읽지 못함, " + (value == null ? "답 없음" : "상태 " + value.status));
        }
        return bytes[0] & 0xff | (bytes[1] & 0xff) << 8;
    }

    /** 어떤 기기는 이것을 부르기 전까지 27바이트짜리 짧은 패킷만 보낸다고 한다. */
    void askLongPackets() throws InterruptedException {
        gatt.requestMtu(517);
        Answer mtu = await("MTU", 10);
        report.add("  MTU: " + (mtu == null ? "답 없음" : mtu.value + ", 상태 " + mtu.status));
    }

    void askFastRadio() throws InterruptedException {
        gatt.setPreferredPhy(BluetoothDevice.PHY_LE_2M_MASK, BluetoothDevice.PHY_LE_2M_MASK, BluetoothDevice.PHY_OPTION_NO_PREFERRED);
        Answer phy = await("무선 방식", 10);
        report.add("  무선 방식: " + (phy == null ? "답 없음" : phy.value + ", 상태 " + phy.status));
    }

    void askShortInterval() throws InterruptedException {
        answers.removeIf(answer -> answer.kind.equals("간격"));
        boolean asked = gatt.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH);
        showInterval("빠른 간격 요청 " + asked);
    }

    /** 공개되지 않은 함수라 막혀 있을 수 있다. 단위는 1.25ms와 10ms이다. */
    boolean askInterval(int interval, int timeout) throws InterruptedException {
        String name = String.format(Locale.ROOT, "간격 %.2fms 요청", interval * 1.25);
        answers.removeIf(answer -> answer.kind.equals("간격"));
        try {
            Object asked = BluetoothGatt.class.getMethod("requestLeConnectionUpdate", int.class, int.class, int.class,
                    int.class, int.class, int.class).invoke(gatt, interval, interval, 0, timeout, 0, 0);
            showInterval(name + " " + asked);
            return true;
        } catch (ReflectiveOperationException e) {
            report.add("  " + name + ": 앱에는 막혀 있음, " + e.getClass().getSimpleName());
            return false;
        }
    }

    private void showInterval(String asked) throws InterruptedException {
        report.add("  " + asked);
        if (await("간격", 6) == null) {
            report.add("  6초 동안 바뀌지 않음");
        }
    }

    /** 앞서 온 다른 답은 버린다. */
    private Answer await(String kind, int seconds) throws InterruptedException {
        long end = System.nanoTime() + seconds * 1_000_000_000L;
        while (true) {
            Answer answer = answers.poll(end - System.nanoTime(), TimeUnit.NANOSECONDS);
            if (answer == null || answer.kind.equals(kind)) {
                return answer;
            }
            if (answer.kind.equals("연결")) {
                return null; // 기다리는 사이에 끊겼다.
            }
        }
    }

    /** 끊긴 것을 보고 나서 닫는다. 바로 닫으면 안드로이드 17은 연결을 그대로 두어 다음 시험에 옛 연결이 남는다. */
    @Override
    public void close() {
        gatt.disconnect();
        try {
            await("연결", 5);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
        gatt.close();
    }

    @Override
    public void onConnectionStateChange(BluetoothGatt g, int status, int state) {
        // 앞 시험의 무선 연결이 남아 있어 그것에 얹혔으면 거의 바로 연결된다.
        report.add("  GATT " + (state == BluetoothProfile.STATE_CONNECTED ? "연결됨" : "끊김") + ", 상태 " + status
                + ", " + (System.nanoTime() - started) / 1_000_000 + "ms 만에");
        answers.add(new Answer("연결", status, state == BluetoothProfile.STATE_CONNECTED));
    }

    @Override
    public void onServicesDiscovered(BluetoothGatt g, int status) {
        answers.add(new Answer("서비스", status, null));
    }

    @Override
    public void onCharacteristicRead(BluetoothGatt g, BluetoothGattCharacteristic c, byte[] value, int status) {
        answers.add(new Answer("값", status, value));
    }

    /** 안드로이드 12까지는 이것이 불린다. */
    @Override
    public void onCharacteristicRead(BluetoothGatt g, BluetoothGattCharacteristic c, int status) {
        answers.add(new Answer("값", status, c.getValue()));
    }

    @Override
    public void onMtuChanged(BluetoothGatt g, int mtu, int status) {
        answers.add(new Answer("MTU", status, mtu));
    }

    @Override
    public void onPhyUpdate(BluetoothGatt g, int tx, int rx, int status) {
        answers.add(new Answer("무선 방식", status, "보내기 " + tx + "M 받기 " + rx + "M"));
    }

    /** 공개되지 않은 콜백이지만 시스템은 연결 간격이 바뀔 때마다 부른다. 그래서 Override를 붙일 수 없다. */
    @SuppressWarnings("unused")
    public void onConnectionUpdated(BluetoothGatt g, int interval, int latency, int timeout, int status) {
        report.add(String.format(Locale.ROOT, "  연결 간격이 바뀜: %.2fms, 건너뛰기 %d, 제한 %dms, 상태 %d",
                interval * 1.25, latency, timeout * 10, status));
        answers.add(new Answer("간격", status, interval));
    }
}
