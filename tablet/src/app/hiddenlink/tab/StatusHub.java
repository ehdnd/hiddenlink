package app.hiddenlink.tab;

import java.util.function.Consumer;

/** 서비스가 알린 마지막 상태를 갖고 있다가 화면에 전한다. 메인 스레드에서만 쓴다. */
final class StatusHub {
    private static LinkStatus current = LinkStatus.STOPPED;
    private static String why = "";
    private static Consumer<LinkStatus> listener;

    private StatusHub() {
    }

    static LinkStatus current() {
        return current;
    }

    /**
     * 아이폰을 찾지 못한 까닭. 모르거나 찾았으면 비어 있다. 엔진의 말 그대로다.
     *
     * <ul><li>{@code refused}: Wi-Fi에 아이폰이 있는데 히든링크가 꺼져 있다.
     * <li>{@code silent}: 접속은 되는데 답이 없거나, 답하는 것이 히든링크가 아니다.
     * <li>{@code closed}: 접속을 받자마자 답 없이 끊는다.
     * <li>{@code blocked}: 코드를 받고는 답 없이 끊는다. 틀린 코드가 여러 번 들어와 아이폰이 막은 것이다.</ul>
     */
    static String why() {
        return why;
    }

    /** 화면이 열려 있는가. */
    static boolean isWatched() {
        return listener != null;
    }

    static void publish(LinkStatus status) {
        current = status;
        if (!status.running()) {
            why = "";
        }
        if (listener != null) {
            listener.accept(status);
        }
    }

    /** 바뀌었으면 true. */
    static boolean publishWhy(String newWhy) {
        if (newWhy.equals(why)) {
            return false;
        }
        why = newWhy;
        if (listener != null) {
            listener.accept(current);
        }
        return true;
    }

    /** 바뀔 때마다 부른다. 그만 받으려면 null을 준다. */
    static void setListener(Consumer<LinkStatus> newListener) {
        listener = newListener;
    }
}
