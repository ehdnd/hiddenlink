package app.hiddenlink.tab;

import java.util.ArrayDeque;

/** 잇따라 실패하면 간격을 늘려 가며 다시 시도하되, 1분에 5번까지만 허용한다. */
final class RestartBudget {
    static final long GIVE_UP = -1;

    private static final int LIMIT = 5;
    private static final long WINDOW_MS = 60_000;
    private static final long FIRST_DELAY_MS = 500;

    private final ArrayDeque<Long> attempts = new ArrayDeque<>();

    /** 다시 시도하기 전에 기다릴 시간. 한도를 넘었으면 {@link #GIVE_UP}. */
    long nextDelay(long nowMs) {
        while (!attempts.isEmpty() && nowMs - attempts.peekFirst() >= WINDOW_MS) {
            attempts.removeFirst();
        }
        if (attempts.size() >= LIMIT) {
            return GIVE_UP;
        }
        long delay = FIRST_DELAY_MS << attempts.size();
        attempts.addLast(nowMs);
        return delay;
    }
}
