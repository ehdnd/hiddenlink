package app.hiddenlink.lab;

import android.content.ClipData;
import android.content.ContentProvider;
import android.content.ContentValues;
import android.content.Intent;
import android.database.Cursor;
import android.database.MatrixCursor;
import android.net.Uri;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.ParcelFileDescriptor;
import android.os.ProxyFileDescriptorCallback;
import android.os.storage.StorageManager;
import android.provider.OpenableColumns;
import android.system.ErrnoException;
import android.system.OsConstants;

import java.io.FileNotFoundException;
import java.io.IOException;
import java.util.concurrent.atomic.AtomicLong;

/**
 * 에어드롭으로 보낼 시험 파일. 실제 파일은 없고, 읽는 쪽이 달라는 대로 천천히 만들어 준다. 그래서 보내는 시간을 이 앱이
 * 정할 수 있고, 그동안 통로가 열려 있다. 보내기 전에 파일을 다 읽어 두는 앱이라면 통로가 열리지 않으므로 그때는 빨리 준다.
 */
public final class SlowFile extends ContentProvider {
    private static final Uri ADDRESS = Uri.parse("content://app.hiddenlink.lab.file/test");
    private static final String NAME = "hiddenlink-test.bin";
    private static final String TYPE = "application/octet-stream";
    private static final long SIZE = 400L << 20;
    private static final int BYTES_PER_SECOND = 256 * 1024;

    private static final AtomicLong read = new AtomicLong();
    private static volatile boolean open;
    private static volatile boolean hurry;

    static void begin() {
        read.set(0);
        hurry = false;
        open = true;
    }

    static void hurry() {
        hurry = true;
    }

    static void slow() {
        hurry = false;
    }

    /** 읽던 쪽에는 오류를 준다. 그러면 보내기가 실패로 끝난다. */
    static void end() {
        open = false;
    }

    static long read() {
        return read.get();
    }

    static Intent share() {
        Intent send = new Intent(Intent.ACTION_SEND).setType(TYPE).putExtra(Intent.EXTRA_STREAM, ADDRESS)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        send.setClipData(ClipData.newRawUri(NAME, ADDRESS));
        return Intent.createChooser(send, null).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
    }

    @Override
    public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        HandlerThread thread = new HandlerThread("slow file");
        thread.start();
        try {
            return getContext().getSystemService(StorageManager.class).openProxyFileDescriptor(
                    ParcelFileDescriptor.MODE_READ_ONLY, new ProxyFileDescriptorCallback() {
                        @Override
                        public long onGetSize() {
                            return SIZE;
                        }

                        @Override
                        public int onRead(long offset, int size, byte[] data) throws ErrnoException {
                            try {
                                Thread.sleep(hurry ? 0 : size * 1000L / BYTES_PER_SECOND);
                            } catch (InterruptedException e) {
                                throw new ErrnoException("read", OsConstants.EINTR);
                            }
                            if (!open) {
                                throw new ErrnoException("read", OsConstants.EIO);
                            }
                            int count = (int) Math.min(size, SIZE - offset);
                            for (int i = 0; i < count; i++) {
                                data[i] = noise(offset + i);
                            }
                            read.addAndGet(count);
                            return count;
                        }

                        @Override
                        public void onRelease() {
                            thread.quitSafely();
                        }
                    }, new Handler(thread.getLooper()));
        } catch (IOException e) {
            thread.quitSafely();
            throw new FileNotFoundException(e.getMessage());
        }
    }

    /** 압축되지 않는 내용. 압축해서 보내면 파일이 한순간에 지나가 통로가 바로 닫힌다. 다시 읽어도 같은 값이 나온다. */
    private static byte noise(long index) {
        long x = (index >>> 3) * 0x9E3779B97F4A7C15L;
        x = (x ^ x >>> 32) * 0xD6E8FEB86659FD93L;
        return (byte) ((x ^ x >>> 32) >>> 8 * (index & 7));
    }

    @Override
    public Cursor query(Uri uri, String[] projection, String selection, String[] arguments, String order) {
        String[] columns = projection != null ? projection : new String[] {OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE};
        Object[] row = new Object[columns.length];
        for (int i = 0; i < columns.length; i++) {
            row[i] = switch (columns[i]) {
                case OpenableColumns.DISPLAY_NAME -> NAME;
                case OpenableColumns.SIZE -> SIZE;
                default -> null;
            };
        }
        MatrixCursor cursor = new MatrixCursor(columns, 1);
        cursor.addRow(row);
        return cursor;
    }

    @Override
    public String getType(Uri uri) {
        return TYPE;
    }

    @Override
    public boolean onCreate() {
        return true;
    }

    @Override
    public Uri insert(Uri uri, ContentValues values) {
        throw new UnsupportedOperationException();
    }

    @Override
    public int delete(Uri uri, String selection, String[] arguments) {
        throw new UnsupportedOperationException();
    }

    @Override
    public int update(Uri uri, ContentValues values, String selection, String[] arguments) {
        throw new UnsupportedOperationException();
    }
}
