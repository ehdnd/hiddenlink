package app.hiddenlink.tab;

import android.app.Activity;
import android.app.AlertDialog;
import android.text.Editable;
import android.text.TextWatcher;
import android.view.View;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.EditText;

import java.util.function.Consumer;

/** 아이폰 화면에 나온 6자리 연결 코드를 묻는 창. */
final class CodeDialog {
    private static final int CODE_LENGTH = 6;

    private final AlertDialog dialog;
    private final EditText input;

    /**
     * @param retry 전에 넣은 코드가 틀려서 다시 묻는 것인가
     * @param typed 화면을 돌리기 전에 적던 숫자
     */
    CodeDialog(Activity activity, boolean retry, String typed, Consumer<String> onCode,
               Runnable onLater) {
        View view = View.inflate(activity, R.layout.dialog_code, null);
        input = view.findViewById(R.id.code);
        dialog = new AlertDialog.Builder(activity)
                .setTitle(R.string.code_title)
                .setMessage(retry ? R.string.code_wrong : R.string.code_first)
                .setView(view)
                .setPositiveButton(R.string.confirm, (d, which) -> onCode.accept(typed()))
                .setNegativeButton(R.string.later, (d, which) -> d.cancel())
                .setOnCancelListener(d -> onLater.run())
                .create();
        dialog.setCanceledOnTouchOutside(false);
        dialog.getWindow().setSoftInputMode(
                WindowManager.LayoutParams.SOFT_INPUT_STATE_ALWAYS_VISIBLE);
        dialog.show();

        Button confirm = dialog.getButton(AlertDialog.BUTTON_POSITIVE);
        input.addTextChangedListener(new TextWatcher() {
            @Override
            public void beforeTextChanged(CharSequence s, int start, int count, int after) {
            }

            @Override
            public void onTextChanged(CharSequence s, int start, int before, int count) {
            }

            @Override
            public void afterTextChanged(Editable text) {
                confirm.setEnabled(text.length() == CODE_LENGTH);
            }
        });
        input.setOnEditorActionListener((v, actionId, event) ->
                confirm.isEnabled() && confirm.performClick());
        input.setText(typed);
        input.setSelection(typed.length());
        input.requestFocus();
    }

    String typed() {
        return input.getText().toString();
    }

    boolean isShowing() {
        return dialog.isShowing();
    }

    void dismiss() {
        dialog.dismiss();
    }
}
