package app.hiddenlink.tab;

/** 아이폰을 찾아볼 네트워크: 탭이 만든 Wi-Fi의 인터페이스 이름, 거기서 탭이 쓰는 주소, 접두사 길이. */
record Net(String name, String address, int prefix) {
}
