package app.hiddenlink.bleprobe;

import android.app.Activity;
import android.app.Instrumentation;
import android.bluetooth.*;
import android.bluetooth.le.*;
import android.content.Context;
import android.os.Bundle;
import android.os.ParcelUuid;
import android.os.SystemClock;
import android.util.Log;

import java.io.InputStream;
import java.io.OutputStream;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;

/** Opens an L2CAP channel in either role and measures it. */
public final class Probe extends Instrumentation {
    static final UUID SERVICE = UUID.fromString("7a1c0001-5d2b-4e0a-9c57-3f4b8b2d9e10");
    static final UUID PSM = UUID.fromString("7a1c0002-5d2b-4e0a-9c57-3f4b8b2d9e10");
    private Bundle args;

    @Override public void onCreate(Bundle arguments) { args = arguments; start(); }

    @Override public void onStart() {
        String result = "ok";
        try {
            Context context = getTargetContext();
            BluetoothManager manager = context.getSystemService(BluetoothManager.class);
            BluetoothAdapter adapter = manager.getAdapter();
            say("adapter on=" + adapter.isEnabled() + " 2M=" + adapter.isLe2MPhySupported() + " extAdv=" + adapter.isLeExtendedAdvertisingSupported()
                    + " multiAdv=" + adapter.isMultipleAdvertisementSupported());
            BluetoothSocket socket = "central".equals(args.getString("role")) ? central(context, adapter) : peripheral(context, manager, adapter);
            measure(socket);
        } catch (Throwable t) {
            result = Log.getStackTraceString(t);
        }
        say("result " + result);
        finish(Activity.RESULT_OK, new Bundle());
    }

    private void say(String text) {
        Log.i("bleprobe", text);
        Bundle b = new Bundle();
        b.putString(REPORT_KEY_STREAMRESULT, text + "\n");
        sendStatus(0, b);
    }

    private BluetoothSocket peripheral(Context context, BluetoothManager manager, BluetoothAdapter adapter) throws Exception {
        BluetoothServerSocket server = adapter.listenUsingInsecureL2capChannel();
        int psm = server.getPsm();
        say("psm " + psm);
        CountDownLatch added = new CountDownLatch(1);
        BluetoothGattServer[] gatt = new BluetoothGattServer[1];
        gatt[0] = manager.openGattServer(context, new BluetoothGattServerCallback() {
            @Override public void onServiceAdded(int status, BluetoothGattService service) { say("service added " + status); added.countDown(); }
            @Override public void onConnectionStateChange(BluetoothDevice device, int status, int state) { say("connection " + state + " status " + status); }
            @Override public void onMtuChanged(BluetoothDevice device, int mtu) { say("mtu " + mtu); }
            @Override public void onPhyUpdate(BluetoothDevice device, int tx, int rx, int status) { say("phy " + tx + "/" + rx); }
            @Override public void onCharacteristicReadRequest(BluetoothDevice device, int id, int offset, BluetoothGattCharacteristic c) {
                gatt[0].sendResponse(device, id, BluetoothGatt.GATT_SUCCESS, offset, new byte[] {(byte) psm, (byte) (psm >> 8)});
            }
        });
        BluetoothGattService service = new BluetoothGattService(SERVICE, BluetoothGattService.SERVICE_TYPE_PRIMARY);
        service.addCharacteristic(new BluetoothGattCharacteristic(PSM, BluetoothGattCharacteristic.PROPERTY_READ, BluetoothGattCharacteristic.PERMISSION_READ));
        gatt[0].addService(service);
        added.await(10, TimeUnit.SECONDS);
        AdvertiseSettings settings = new AdvertiseSettings.Builder().setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY)
                .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_HIGH).setConnectable(true).setTimeout(0).build();
        AdvertiseData data = new AdvertiseData.Builder().setIncludeDeviceName(false).setIncludeTxPowerLevel(false).addServiceUuid(new ParcelUuid(SERVICE)).build();
        AdvertiseCallback callback = new AdvertiseCallback() {
            @Override public void onStartSuccess(AdvertiseSettings s) { say("advertising"); }
            @Override public void onStartFailure(int error) { say("advertising failed " + error); }
        };
        adapter.getBluetoothLeAdvertiser().startAdvertising(settings, data, callback);
        BluetoothSocket socket = server.accept(90_000);
        adapter.getBluetoothLeAdvertiser().stopAdvertising(callback);
        return socket;
    }

    private BluetoothSocket central(Context context, BluetoothAdapter adapter) throws Exception {
        LinkedBlockingQueue<BluetoothDevice> found = new LinkedBlockingQueue<>();
        ScanCallback scan = new ScanCallback() {
            @Override public void onScanResult(int type, ScanResult r) { found.offer(r.getDevice()); }
            @Override public void onScanFailed(int error) { say("scan failed " + error); }
        };
        adapter.getBluetoothLeScanner().startScan(List.of(new ScanFilter.Builder().setServiceUuid(new ParcelUuid(SERVICE)).build()),
                new ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build(), scan);
        BluetoothDevice device = found.poll(60, TimeUnit.SECONDS);
        adapter.getBluetoothLeScanner().stopScan(scan);
        if (device == null) throw new IllegalStateException("no peer found");
        say("found " + device);
        LinkedBlockingQueue<Integer> psm = new LinkedBlockingQueue<>();
        BluetoothGatt gatt = device.connectGatt(context, false, new BluetoothGattCallback() {
            @Override public void onConnectionStateChange(BluetoothGatt g, int status, int state) {
                say("connection " + state + " status " + status);
                if (state == BluetoothProfile.STATE_CONNECTED) {
                    say("priority " + g.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH));
                    g.setPreferredPhy(BluetoothDevice.PHY_LE_2M_MASK, BluetoothDevice.PHY_LE_2M_MASK, BluetoothDevice.PHY_OPTION_NO_PREFERRED);
                    g.discoverServices();
                }
            }
            @Override public void onPhyUpdate(BluetoothGatt g, int tx, int rx, int status) { say("phy " + tx + "/" + rx + " status " + status); }
            @Override public void onServicesDiscovered(BluetoothGatt g, int status) {
                BluetoothGattService s = g.getService(SERVICE);
                say("services " + status + " ours=" + (s != null));
                if (s != null) g.readCharacteristic(s.getCharacteristic(PSM));
            }
            @Override public void onCharacteristicRead(BluetoothGatt g, BluetoothGattCharacteristic c, byte[] v, int status) {
                psm.offer((v[0] & 0xff) | (v[1] & 0xff) << 8);
            }
        }, BluetoothDevice.TRANSPORT_LE, BluetoothDevice.PHY_LE_2M_MASK | BluetoothDevice.PHY_LE_1M_MASK);
        Integer number = psm.poll(40, TimeUnit.SECONDS);
        if (number == null) throw new IllegalStateException("no PSM");
        say("psm " + number);
        BluetoothSocket socket = device.createInsecureL2capChannel(number);
        socket.connect();
        return socket;
    }

    /** The peer sends 256 KB of a pattern; then we send 256 KB back. */
    private void measure(BluetoothSocket socket) throws Exception {
        say("open: type " + socket.getConnectionType() + " tx " + socket.getMaxTransmitPacketSize() + " rx " + socket.getMaxReceivePacketSize());
        InputStream in = socket.getInputStream();
        OutputStream out = socket.getOutputStream();
        int total = 256 * 1024;
        byte[] buffer = new byte[65536];
        long start = SystemClock.elapsedRealtime();
        int got = 0;
        while (got < total) {
            int n = in.read(buffer);
            if (n < 0) throw new IllegalStateException("closed after " + got);
            for (int i = 0; i < n; i++) if (buffer[i] != (byte) ((got + i) * 31)) throw new IllegalStateException("wrong byte at " + (got + i));
            got += n;
        }
        long ms = SystemClock.elapsedRealtime() - start;
        say("received " + got + " in " + ms + " ms = " + got * 8 / Math.max(ms, 1) + " kbit/s");
        byte[] data = new byte[total];
        for (int i = 0; i < total; i++) data[i] = (byte) (i * 31);
        start = SystemClock.elapsedRealtime();
        out.write(data);
        out.flush();
        int answer = in.read();
        ms = SystemClock.elapsedRealtime() - start;
        say("sent " + total + " in " + ms + " ms = " + total * 8L / Math.max(ms, 1) + " kbit/s, answer " + answer);
        socket.close();
    }
}
