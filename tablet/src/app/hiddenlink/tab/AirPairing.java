package app.hiddenlink.tab;

import java.security.GeneralSecurityException;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.security.spec.ECGenParameterSpec;
import java.util.Arrays;
import java.util.Base64;

/**
 * 에어드롭 통로에서 탭과 아이폰이 서로를 알아보는 데 쓰는 것. 통로에는 가까이 있는 누구나 들어올 수 있다.
 *
 * @param key  이 탭의 비밀 키(PKCS #8). base64
 * @param code 아이폰에 QR 코드로 건네는 것: 탭의 공개 키를 확인할 SHA-256 값과, 아이폰이 대야 하는 비밀값. base64url
 */
record AirPairing(String key, String code) {
    private static final int POINT_BYTES = 65; // 공개 키의 맨 끝에 있는 점
    private static final int HASH_BYTES = 32;
    private static final int SECRET_BYTES = 32;

    static AirPairing create() {
        try {
            KeyPairGenerator generator = KeyPairGenerator.getInstance("EC");
            generator.initialize(new ECGenParameterSpec("secp256r1"));
            KeyPair keys = generator.generateKeyPair();
            byte[] publicKey = keys.getPublic().getEncoded();
            MessageDigest hash = MessageDigest.getInstance("SHA-256");
            hash.update(publicKey, publicKey.length - POINT_BYTES, POINT_BYTES);
            byte[] secret = new byte[SECRET_BYTES];
            new SecureRandom().nextBytes(secret);

            byte[] code = Arrays.copyOf(hash.digest(), HASH_BYTES + SECRET_BYTES);
            System.arraycopy(secret, 0, code, HASH_BYTES, SECRET_BYTES);
            return new AirPairing(Base64.getEncoder().encodeToString(keys.getPrivate().getEncoded()),
                    Base64.getUrlEncoder().withoutPadding().encodeToString(code));
        } catch (GeneralSecurityException e) {
            throw new IllegalStateException(e); // 모든 Android에 있는 것만 쓴다.
        }
    }

    /** 아이폰이 대야 하는 비밀값. base64 */
    String secret() {
        byte[] bytes = Base64.getUrlDecoder().decode(code);
        return Base64.getEncoder().encodeToString(
                Arrays.copyOfRange(bytes, HASH_BYTES, bytes.length));
    }

    String qrText() {
        return "hiddenlink://tab?k=" + code;
    }
}
