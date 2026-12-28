package app.hiddenlink.tab;

import static org.junit.Assert.assertArrayEquals;
import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertNotEquals;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

import java.security.KeyFactory;
import java.security.interfaces.ECPrivateKey;
import java.security.spec.PKCS8EncodedKeySpec;
import java.util.Arrays;
import java.util.Base64;

/** 공개 키의 해시가 비밀 키와 맞는지는 에뮬레이터에서 엔진과 아이폰 자리의 프로그램이 확인한다. */
public class AirPairingTest {
    @Test
    public void hasAKeyForTheEngine() throws Exception {
        byte[] key = Base64.getDecoder().decode(AirPairing.create().key());
        ECPrivateKey read = (ECPrivateKey) KeyFactory.getInstance("EC")
                .generatePrivate(new PKCS8EncodedKeySpec(key));
        assertEquals(256, read.getParams().getOrder().bitLength());
    }

    @Test
    public void handsHashAndSecretToThePhone() {
        AirPairing pairing = AirPairing.create();
        String text = pairing.qrText();
        assertTrue(text, text.matches("hiddenlink://tab\\?k=[A-Za-z0-9_-]{86}"));
        byte[] code = Base64.getUrlDecoder().decode(text.substring(text.indexOf('=') + 1));
        assertEquals(64, code.length);
        assertArrayEquals(Arrays.copyOfRange(code, 32, 64),
                Base64.getDecoder().decode(pairing.secret()));
    }

    @Test
    public void isNewEveryTime() {
        AirPairing one = AirPairing.create();
        AirPairing other = AirPairing.create();
        assertNotEquals(one.key(), other.key());
        assertNotEquals(one.code().substring(0, 43), other.code().substring(0, 43));
        assertNotEquals(one.secret(), other.secret());
    }
}
