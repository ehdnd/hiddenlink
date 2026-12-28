package app.hiddenlink.tab;

import java.util.function.Consumer;

/** 서비스가 알린 마지막 상태를 갖고 있다가 화면에 전한다. 메인 스레드에서만 쓴다. */
final class StatusHub {
    private static LinkStatus current = LinkStatus.STOPPED;
    private static Consumer<LinkStatus> listener;
    private static Runnable onPhoneFound;

    private StatusHub() {
    }

    static LinkStatus current() {
        return current;
    }

    /** 화면이 열려 있는가. */
    static boolean isWatched() {
        return listener != null;
    }

    static void publish(LinkStatus status) {
        current = status;
        if (listener != null) {
            listener.accept(status);
        }
        if (onPhoneFound != null && status.phoneFound()) {
            onPhoneFound.run();
        }
    }

    /** 바뀔 때마다 부른다. 그만 받으려면 null을 준다. */
    static void setListener(Consumer<LinkStatus> newListener) {
        listener = newListener;
    }

    /** 화면이 다른 창에 가려 있어도, 아이폰을 만난 상태가 전해질 때마다 부른다. 그만 받으려면 null을 준다. */
    static void setOnPhoneFound(Runnable newOnPhoneFound) {
        onPhoneFound = newOnPhoneFound;
    }
}
