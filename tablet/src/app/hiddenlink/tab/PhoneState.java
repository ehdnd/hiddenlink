package app.hiddenlink.tab;

/**
 * 아이폰과의 연결 상태.
 *
 * @param address 찾은 아이폰의 IP 주소. 아직 못 찾았으면 비어 있다.
 * @param udp     통화와 게임에 쓰이는 UDP까지 되는가
 * @param why     아이폰을 찾지 못한 까닭. 모르거나 찾았으면 비어 있다. 엔진의 말 그대로다.
 *                <ul><li>{@code refused}: Wi-Fi에 아이폰이 있는데 히든링크가 꺼져 있다.
 *                <li>{@code silent}: 접속은 되는데 답이 없거나, 답하는 것이 히든링크가 아니다.
 *                <li>{@code closed}: 접속을 받자마자 답 없이 끊는다.
 *                <li>{@code blocked}: 코드를 받고는 답 없이 끊는다. 틀린 코드가 여러 번 들어와 아이폰이 막은 것이다.</ul>
 */
record PhoneState(Kind kind, String address, boolean udp, String why) {

    enum Kind {
        IDLE, SEARCHING, AUTH_FAILED, NO_INTERNET, UP,
        /** 엔진이 아니라 앱이 정하는 상태: 사용자가 방금 넣은 코드의 결과를 기다린다. */
        CHECKING_CODE
    }

    static final PhoneState IDLE = new PhoneState(Kind.IDLE, "", false, "");

    PhoneState checkingCode() {
        return new PhoneState(Kind.CHECKING_CODE, address, false, "");
    }
}
