package app.hiddenlink.tab;

import static org.junit.Assert.assertEquals;

import org.junit.Test;

public class RestartBudgetTest {
    @Test
    public void waitsLongerAndGivesUpAfterFiveAttemptsInAMinute() {
        RestartBudget budget = new RestartBudget();
        assertEquals(500, budget.nextDelay(0));
        assertEquals(1_000, budget.nextDelay(600));
        assertEquals(2_000, budget.nextDelay(1_700));
        assertEquals(4_000, budget.nextDelay(3_800));
        assertEquals(8_000, budget.nextDelay(7_900));
        assertEquals(RestartBudget.GIVE_UP, budget.nextDelay(16_000));
    }

    @Test
    public void forgetsAttemptsOlderThanAMinute() {
        RestartBudget budget = new RestartBudget();
        for (int i = 0; i < 5; i++) {
            budget.nextDelay(i * 1_000);
        }
        assertEquals(RestartBudget.GIVE_UP, budget.nextDelay(59_999));
        assertEquals(8_000, budget.nextDelay(60_000));
        assertEquals(500, budget.nextDelay(200_000));
    }
}
