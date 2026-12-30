package app.hiddenlink.tab;

import android.content.ClipData;
import android.content.ContentProvider;
import android.content.ContentValues;
import android.content.Context;
import android.content.Intent;
import android.database.Cursor;
import android.database.MatrixCursor;
import android.net.Uri;
import android.os.ParcelFileDescriptor;
import android.provider.OpenableColumns;

import java.io.File;
import java.io.FileNotFoundException;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;

/** 탭의 공유 창을 열려면 보낼 것이 있어야 한다. 창은 통로를 열려고 띄우는 것이라 이 파일은 대개 아무에게도 가지 않는다. */
public final class ShareFile extends ContentProvider {
    private static final Uri ADDRESS = Uri.parse("content://app.hiddenlink.tab.share/file");
    private static final String NAME = "hiddenlink.txt";
    private static final String TYPE = "application/octet-stream"; // 글이나 사진이면 앱마다 다르게 다룬다
    private static volatile String lastReader; // 창을 연 뒤로 아무도 읽지 않았으면 null

    /** 시스템의 공유 창. */
    static Intent window() {
        lastReader = null;
        Intent send = new Intent(Intent.ACTION_SEND)
                .setType(TYPE)
                .putExtra(Intent.EXTRA_STREAM, ADDRESS)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        send.setClipData(ClipData.newRawUri(NAME, ADDRESS)); // 읽을 권한은 여기 적힌 주소에 붙는다.
        return Intent.createChooser(send, null);
    }

    private static byte[] content(Context context) {
        return context.getString(R.string.share_file).getBytes(StandardCharsets.UTF_8);
    }

    @Override
    public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        File file = new File(getContext().getCacheDir(), NAME);
        try {
            Files.write(file.toPath(), content(getContext()));
        } catch (IOException e) {
            throw new FileNotFoundException(e.getMessage());
        }
        return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY);
    }

    @Override
    public Cursor query(Uri uri, String[] projection, String selection, String[] arguments,
                        String order) {
        recordReader();
        String[] columns = projection != null ? projection
                : new String[] {OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE};
        MatrixCursor cursor = new MatrixCursor(columns, 1);
        MatrixCursor.RowBuilder row = cursor.newRow();
        for (String column : columns) {
            row.add(switch (column) {
                case OpenableColumns.DISPLAY_NAME -> NAME;
                case OpenableColumns.SIZE -> content(getContext()).length;
                default -> null;
            });
        }
        return cursor;
    }

    /** 창에서 고른 앱은 파일의 이름부터 읽는다. 그래서 Quick Share까지 눌렀는지를 시험 기록에서 알 수 있다. */
    private void recordReader() {
        String reader = getCallingPackage();
        if (reader != null && !reader.equals(lastReader)) {
            lastReader = reader;
            new TrialLog(getContext().getFilesDir().toPath()).add("공유할 파일을 읽은 앱: " + reader);
        }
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
