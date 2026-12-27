package app.hiddenlink.tab;

/** 자동으로 연결되지 않을 때 아이폰의 'IP 구성 > 수동'에 넣을 값. 라우터 칸은 항상 비워 둔다. */
record ManualIp(String address, String mask) {

    /** 끝자리는 200. 그 주소를 탭이 쓰고 있거나 네트워크에 없는 주소면 비어 있는 다른 주소를 고른다. */
    static ManualIp forNetwork(Net net) {
        int own = Ipv4.parse(net.address());
        int mask = Ipv4.mask(net.prefix());
        int broadcast = own | ~mask;
        int host = own & ~0xff | 200;
        boolean insideNetwork = (host & mask) == (own & mask) && (host & ~mask) != 0;
        if (!insideNetwork) {
            host = broadcast - 1;
        }
        if (host == own) {
            host--;
        }
        return new ManualIp(Ipv4.format(host), Ipv4.format(mask));
    }
}
