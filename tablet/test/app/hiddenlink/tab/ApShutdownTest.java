package app.hiddenlink.tab;

import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

public class ApShutdownTest {
    private final ApShutdown shutdown = new ApShutdown();

    @Test
    public void nothingToWaitForWithoutNews() {
        assertFalse(shutdown.isGoingOn(0));
        shutdown.closed(10_000);
        assertFalse(shutdown.isGoingOn(10_000));
    }

    @Test
    public void lastsUntilTheSystemHasTurnedItOff() {
        shutdown.changed(true);
        shutdown.closed(10_000);
        assertTrue(shutdown.isGoingOn(10_000));
        assertTrue(shutdown.isGoingOn(14_999));
        shutdown.changed(false);
        assertFalse(shutdown.isGoingOn(10_300));
    }

    @Test
    public void doesNotLastForeverWhenTheNewsIsMissed() {
        shutdown.changed(true);
        shutdown.closed(10_000);
        assertFalse(shutdown.isGoingOn(15_000));
    }

    @Test
    public void doesNotWaitForTheWifiOfAnotherApp() {
        shutdown.changed(true);
        shutdown.requested();
        shutdown.closed(10_000);
        assertFalse(shutdown.isGoingOn(10_000));
    }
}
