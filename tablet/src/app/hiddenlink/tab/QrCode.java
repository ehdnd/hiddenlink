package app.hiddenlink.tab;

import android.graphics.Bitmap;
import android.graphics.Color;

import com.google.zxing.BarcodeFormat;
import com.google.zxing.EncodeHintType;
import com.google.zxing.WriterException;
import com.google.zxing.common.BitMatrix;
import com.google.zxing.qrcode.QRCodeWriter;

import java.nio.charset.StandardCharsets;
import java.util.Map;

/** QR 코드를 한 칸이 1픽셀인 그림으로 만든다. 화면에서 흐려지지 않게 키우는 일은 보여 주는 쪽이 한다. */
final class QrCode {
    private QrCode() {
    }

    static Bitmap render(String text) {
        BitMatrix cells;
        try {
            cells = new QRCodeWriter().encode(text, BarcodeFormat.QR_CODE, 0, 0, hints(text));
        } catch (WriterException e) {
            throw new IllegalArgumentException(e); // 이 앱이 만드는 글은 길어야 백 자 남짓이라 넘칠 수 없다.
        }
        int size = cells.getWidth();
        int[] pixels = new int[size * size];
        for (int y = 0; y < size; y++) {
            for (int x = 0; x < size; x++) {
                pixels[y * size + x] = cells.get(x, y) ? Color.BLACK : Color.WHITE;
            }
        }
        return Bitmap.createBitmap(pixels, size, size, Bitmap.Config.ARGB_8888);
    }

    /** 글자 집합 표시(ECI)를 모르는 카메라도 있으므로 꼭 필요할 때만 넣는다. */
    private static Map<EncodeHintType, Object> hints(String text) {
        return StandardCharsets.US_ASCII.newEncoder().canEncode(text)
                ? Map.of() : Map.of(EncodeHintType.CHARACTER_SET, "UTF-8");
    }
}
