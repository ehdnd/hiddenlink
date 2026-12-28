package app.hiddenlink.tab;

import android.view.View;
import android.widget.TextView;

/** 연결 단계 하나를 보여 주는 카드. */
final class StepCard {
    private final int number;
    private final TextView title;
    private final TextView badge;
    private final TextView state;
    private final TextView detail;
    private final View progress;

    StepCard(View card, int number, int title) {
        this.number = number;
        this.title = card.findViewById(R.id.step_title);
        badge = card.findViewById(R.id.step_badge);
        state = card.findViewById(R.id.step_state);
        detail = card.findViewById(R.id.step_detail);
        progress = card.findViewById(R.id.step_progress);
        setTitle(title);
    }

    void setTitle(int text) {
        title.setText(text);
    }

    void show(LinkStatus.Step step, int stateText, String detailText) {
        badge.setText(step == LinkStatus.Step.DONE ? "" : String.valueOf(number));
        badge.setBackgroundResource(switch (step) {
            case OFF -> R.drawable.badge_off;
            case WORKING -> R.drawable.badge_working;
            case DONE -> R.drawable.badge_done;
            case NEEDS_USER -> R.drawable.badge_needs_user;
        });
        badge.setTextColor(badge.getContext().getColor(switch (step) {
            case OFF, DONE -> R.color.text_secondary;
            case WORKING -> R.color.accent;
            case NEEDS_USER -> R.color.attention;
        }));
        state.setText(stateText);
        state.setTextColor(state.getContext().getColor(switch (step) {
            case OFF -> R.color.text_secondary;
            case WORKING, DONE -> R.color.text;
            case NEEDS_USER -> R.color.attention;
        }));
        detail.setText(detailText);
        detail.setVisibility(detailText.isEmpty() ? View.GONE : View.VISIBLE);
        progress.setVisibility(step == LinkStatus.Step.WORKING ? View.VISIBLE : View.GONE);
    }
}
