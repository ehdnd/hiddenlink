package app.hiddenlink.lab;

import android.annotation.SuppressLint;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothGatt;
import android.bluetooth.BluetoothGattCharacteristic;
import android.bluetooth.BluetoothGattServer;
import android.bluetooth.BluetoothGattServerCallback;
import android.bluetooth.BluetoothGattService;
import android.bluetooth.BluetoothManager;
import android.bluetooth.BluetoothServerSocket;
import android.bluetooth.BluetoothSocket;
import android.bluetooth.le.AdvertiseCallback;
import android.bluetooth.le.AdvertiseData;
import android.bluetooth.le.AdvertiseSettings;
import android.bluetooth.le.BluetoothLeAdvertiser;
import android.bluetooth.le.BluetoothLeScanner;
import android.bluetooth.le.ScanCallback;
import android.bluetooth.le.ScanFilter;
import android.bluetooth.le.ScanResult;
import android.bluetooth.le.ScanSettings;
import android.content.Context;
import android.os.ParcelUuid;

import java.io.IOException;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.Callable;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;

/** 짝짓기 없는 블루투스 통로를 두 방법으로, 그리고 둘을 함께 열어 재 본다. */
@SuppressLint("MissingPermission") // 시험을 시작하기 전에 받는다.
final class BleTest {
    /** 아이폰 앱의 LabBluetooth와 맞춘 값. */
    private static final UUID TABLET_SERVICE = UUID.fromString("7a1c0001-5d2b-4e0a-9c57-3f4b8b2d9e10");
    private static final UUID PHONE_SERVICE = UUID.fromString("7a1c0011-5d2b-4e0a-9c57-3f4b8b2d9e10");
    private static final UUID PSM = UUID.fromString("abdd3056-28fa-441d-a470-55a75a52553a");
    private static final int FIND_SECONDS = 40;
    private static final long MEASURE_MS = 5_000;
    private static final int HOLD_MINUTES = 30;

    private final Context context;
    private final BluetoothManager manager;
    private final BluetoothAdapter adapter;
    private final Report report;

    BleTest(Context context, Report report) {
        this.context = context;
        this.report = report;
        manager = context.getSystemService(BluetoothManager.class);
        adapter = manager.getAdapter();
    }

    boolean isReady() {
        return adapter != null && adapter.isEnabled();
    }

    /** 1. 탭이 알리고 아이폰이 연결한다. */
    void tabletAdvertises() throws IOException, InterruptedException {
        report.title("블루투스 1: 탭이 알리고 아이폰이 연결");
        try (BluetoothServerSocket server = adapter.listenUsingInsecureL2capChannel();
             BluetoothSocket socket = waitForPhone(server)) {
            Meter meter = open(socket);
            try (meter; Gatt gatt = new Gatt(context, socket.getRemoteDevice(), report)) {
                report.add("처음 그대로: " + meter.all(MEASURE_MS));
                gatt.waitUntilConnected();
                gatt.askLongPackets();
                gatt.askFastRadio();
                report.add("긴 패킷과 2M: " + meter.all(MEASURE_MS));
                gatt.askShortInterval();
                report.add("빠른 간격: " + meter.all(MEASURE_MS));
                if (gatt.askInterval(12, 600)) { // 아이폰이 받아 주는 가장 짧은 간격
                    report.add("15ms: " + meter.all(MEASURE_MS));
                }
            }
        }
    }

    /** 2. 아이폰이 알리고 탭이 연결한다. */
    void phoneAdvertises() throws IOException, InterruptedException {
        report.title("블루투스 2: 아이폰이 알리고 탭이 연결");
        BluetoothDevice phone = findPhone();
        try (Gatt gatt = new Gatt(context, phone, report)) {
            gatt.waitUntilConnected();
            int psm = gatt.readPsm(PHONE_SERVICE, PSM);
            try (BluetoothSocket socket = phone.createInsecureL2capChannel(psm)) {
                socket.connect();
                try (Meter meter = open(socket)) {
                    report.add("처음 그대로: " + meter.all(MEASURE_MS));
                    gatt.askLongPackets();
                    gatt.askFastRadio();
                    report.add("긴 패킷과 2M: " + meter.all(MEASURE_MS));
                    gatt.askShortInterval();
                    report.add("빠른 간격: " + meter.all(MEASURE_MS));
                    if (gatt.askInterval(6, 500)) {
                        report.add("7.5ms: " + meter.all(MEASURE_MS));
                    }
                }
            }
        }
    }

    /** 3. 두 통로를 함께 쓰면 합이 더 빨라지는지 본다. */
    void both() throws IOException, InterruptedException {
        report.title("블루투스 1과 2를 한꺼번에");
        try (BluetoothServerSocket server = adapter.listenUsingInsecureL2capChannel();
             BluetoothSocket first = waitForPhone(server); Meter one = open(first)) {
            BluetoothDevice phone = findPhone();
            report.add("  시스템이 보기에 " + (phone.equals(first.getRemoteDevice()) ? "같은 기기" : "다른 기기"));
            try (Gatt gatt = new Gatt(context, phone, report)) {
                gatt.waitUntilConnected();
                int psm = gatt.readPsm(PHONE_SERVICE, PSM);
                try (BluetoothSocket second = phone.createInsecureL2capChannel(psm)) {
                    second.connect();
                    try (Meter two = open(second)) {
                        gatt.askLongPackets();
                        gatt.askFastRadio();
                        gatt.askShortInterval();
                        report.add("한꺼번에: 받기 " + sum(() -> one.downloadRate(MEASURE_MS), () -> two.downloadRate(MEASURE_MS))
                                + ", 보내기 " + sum(() -> one.uploadRate(MEASURE_MS), () -> two.uploadRate(MEASURE_MS)));
                    }
                }
            }
        }
    }

    private static String sum(Callable<Double> one, Callable<Double> two) throws IOException, InterruptedException {
        ExecutorService workers = Executors.newFixedThreadPool(2);
        try {
            Future<Double> first = workers.submit(one);
            Future<Double> second = workers.submit(two);
            return Meter.speed(first.get()) + " + " + Meter.speed(second.get());
        } catch (ExecutionException e) {
            throw new IOException(e.getCause().getMessage(), e.getCause());
        } finally {
            workers.shutdownNow();
        }
    }

    /** 아이폰 화면을 끈 채로 통로가 얼마나 이어지는지, 끊기면 얼마 만에 돌아오는지 본다. */
    void hold() throws InterruptedException {
        report.title("화면을 꺼도 이어지는지: 연결되면 아이폰을 잠그고 그대로 두세요");
        long end = System.nanoTime() + HOLD_MINUTES * 60_000_000_000L;
        while (System.nanoTime() < end) {
            try (BluetoothServerSocket server = adapter.listenUsingInsecureL2capChannel();
                 BluetoothSocket socket = waitForPhone(server);
                 Meter meter = open(socket)) {
                ping(meter, end);
            } catch (IOException e) {
                report.add("다시 기다림: " + e.getMessage());
                Thread.sleep(2_000);
            }
        }
    }

    private void ping(Meter meter, long end) throws InterruptedException {
        long opened = System.nanoTime();
        try {
            for (int round = 0; System.nanoTime() < end; round++) {
                String times = meter.roundTrips(3);
                if (round % 12 == 0) { // 1분마다 적는다.
                    report.add("이어져 있음, " + times);
                }
                Thread.sleep(5_000);
            }
        } catch (IOException e) {
            report.add("끊김, " + (System.nanoTime() - opened) / 1_000_000_000L + "초 동안 이어졌음: " + e.getMessage());
        }
    }

    private Meter open(BluetoothSocket socket) throws IOException {
        int unit = socket.getMaxTransmitPacketSize();
        report.add("  통로 열림, 한 번에 보내기 " + unit + " 받기 " + socket.getMaxReceivePacketSize());
        return new Meter(socket.getInputStream(), socket.getOutputStream(), Math.max(20, Math.min(unit, 65_535)), socket);
    }

    private BluetoothSocket waitForPhone(BluetoothServerSocket server) throws IOException, InterruptedException {
        int psm = server.getPsm();
        CountDownLatch added = new CountDownLatch(1);
        BluetoothGattServer[] gatt = new BluetoothGattServer[1];
        gatt[0] = manager.openGattServer(context, new BluetoothGattServerCallback() {
            @Override
            public void onServiceAdded(int status, BluetoothGattService service) {
                added.countDown();
            }

            @Override
            public void onCharacteristicReadRequest(BluetoothDevice device, int id, int offset, BluetoothGattCharacteristic c) {
                byte[] value = {(byte) psm, (byte) (psm >> 8)};
                gatt[0].sendResponse(device, id, BluetoothGatt.GATT_SUCCESS, offset, offset == 0 ? value : new byte[0]);
            }
        });
        if (gatt[0] == null) {
            throw new IOException("GATT 서버를 열지 못함");
        }
        BluetoothGattService service = new BluetoothGattService(TABLET_SERVICE, BluetoothGattService.SERVICE_TYPE_PRIMARY);
        service.addCharacteristic(new BluetoothGattCharacteristic(PSM,
                BluetoothGattCharacteristic.PROPERTY_READ, BluetoothGattCharacteristic.PERMISSION_READ));
        gatt[0].addService(service);
        added.await(10, TimeUnit.SECONDS);

        AdvertiseCallback advertising = new AdvertiseCallback() {
            @Override
            public void onStartSuccess(AdvertiseSettings settings) {
                report.add("  알리는 중, 아이폰을 기다림");
            }

            @Override
            public void onStartFailure(int error) {
                report.add("  알리지 못함, 오류 " + error);
            }
        };
        BluetoothLeAdvertiser advertiser = adapter.getBluetoothLeAdvertiser();
        advertiser.startAdvertising(new AdvertiseSettings.Builder()
                        .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY)
                        .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_HIGH)
                        .setConnectable(true).setTimeout(0).build(),
                new AdvertiseData.Builder().setIncludeDeviceName(false).setIncludeTxPowerLevel(false)
                        .addServiceUuid(new ParcelUuid(TABLET_SERVICE)).build(), advertising);
        try {
            return server.accept(FIND_SECONDS * 1000);
        } catch (IOException e) {
            throw new IOException("아이폰이 " + FIND_SECONDS + "초 동안 오지 않음, " + e.getMessage(), e);
        } finally {
            advertiser.stopAdvertising(advertising);
            gatt[0].close(); // 남겨 두면 다음 시험에서 아이폰이 옛 통로 번호를 읽는다.
        }
    }

    private BluetoothDevice findPhone() throws IOException, InterruptedException {
        LinkedBlockingQueue<ScanResult> found = new LinkedBlockingQueue<>();
        ScanCallback scan = new ScanCallback() {
            @Override
            public void onScanResult(int type, ScanResult result) {
                found.add(result);
            }

            @Override
            public void onScanFailed(int error) {
                report.add("  찾기를 시작하지 못함, 오류 " + error);
            }
        };
        BluetoothLeScanner scanner = adapter.getBluetoothLeScanner();
        scanner.startScan(
                List.of(new ScanFilter.Builder().setServiceUuid(new ParcelUuid(PHONE_SERVICE)).build()),
                new ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build(), scan);
        ScanResult result = found.poll(FIND_SECONDS, TimeUnit.SECONDS);
        scanner.stopScan(scan);
        if (result == null) {
            throw new IOException("아이폰을 " + FIND_SECONDS + "초 동안 찾지 못함");
        }
        report.add("  아이폰을 찾음, 신호 " + result.getRssi());
        return result.getDevice();
    }
}
