package app.hiddenlink.tab;

/**
 * 아이폰과의 연결 상태.
 *
 * @param address 찾은 아이폰의 IP 주소. 아직 못 찾았으면 비어 있다.
 * @param udp     통화와 게임에 쓰이는 UDP까지 되는가
 */
record PhoneState(Kind kind, String address, boolean udp) {

    enum Kind {
        IDLE, SEARCHING, AUTH_FAILED, NO_INTERNET, UP,
        /** 엔진이 아니라 앱이 정하는 상태: 사용자가 방금 넣은 코드의 결과를 기다린다. */
        CHECKING_CODE
    }

    static final PhoneState IDLE = new PhoneState(Kind.IDLE, "", false);

    PhoneState checkingCode() {
        return new PhoneState(Kind.CHECKING_CODE, address, false);
    }
}
