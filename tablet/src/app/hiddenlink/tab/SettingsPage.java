package app.hiddenlink.tab;

import android.view.View;
import android.widget.EditText;
import android.widget.RadioGroup;
import android.widget.TextView;

import java.util.Map;
import java.util.Set;

/** 설정 화면의 입력 칸들. */
final class SettingsPage {
    private static final Map<SettingsForm.Issue, Integer> ERROR_VIEWS = Map.of(
            SettingsForm.Issue.SSID_LENGTH, R.id.ssid_error,
            SettingsForm.Issue.PASSWORD_LENGTH, R.id.password_length_error,
            SettingsForm.Issue.PASSWORD_CHARACTERS, R.id.password_characters_error,
            SettingsForm.Issue.PORT, R.id.port_error,
            SettingsForm.Issue.PHONE_ADDRESS, R.id.phone_address_error,
            SettingsForm.Issue.DNS, R.id.dns_error);

    private final View root;
    private final RadioGroup wifiMode;
    private final RadioGroup band;
    private final EditText ssid;
    private final EditText password;
    private final EditText port;
    private final EditText phoneAddress;
    private final EditText dns;

    SettingsPage(View root) {
        this.root = root;
        wifiMode = root.findViewById(R.id.wifi_mode);
        band = root.findViewById(R.id.band);
        ssid = root.findViewById(R.id.ssid);
        password = root.findViewById(R.id.password);
        port = root.findViewById(R.id.port);
        phoneAddress = root.findViewById(R.id.phone_address);
        dns = root.findViewById(R.id.dns);
        root.findViewById(R.id.wifi_mode_built_in)
                .setEnabled(SettingsStore.canCreateHiddenWifi());
        wifiMode.setOnCheckedChangeListener((group, id) -> renderWifiMode());
    }

    /**
     * 보던 자리는 열려 있는 동안에만 저장한다. 닫힌 채로 저장하면, 시스템이 앱을 종료했다가 되살린 뒤 처음 열 때 맨 위가 아니라
     * 그 자리에서 열린다.
     */
    void show(boolean show) {
        root.setVisibility(show ? View.VISIBLE : View.GONE);
        root.findViewById(R.id.settings_scroll).setSaveEnabled(show);
    }

    void fill(LinkSettings settings) {
        wifiMode.check(settings.wifiMode() == LinkSettings.WifiMode.BUILT_IN
                ? R.id.wifi_mode_built_in : R.id.wifi_mode_external);
        band.check(switch (settings.band()) {
            case AUTO -> R.id.band_auto;
            case GHZ_5 -> R.id.band_5ghz;
            case GHZ_2 -> R.id.band_2ghz;
        });
        ssid.setText(settings.ssid());
        password.setText(settings.password());
        port.setText(String.valueOf(settings.port()));
        phoneAddress.setText(settings.phoneAddress());
        dns.setText(String.join(", ", settings.dns()));
        showIssues(Set.of());
        root.findViewById(R.id.settings_scroll).scrollTo(0, 0); // 지난번에 보던 자리가 남아 있다.
    }

    /** 잘못 적은 칸이 있으면 그 아래에 이유를 보여 주고 null을 돌려준다. */
    LinkSettings read(String code) {
        SettingsForm form = new SettingsForm(text(ssid), text(password), text(port),
                text(phoneAddress), text(dns));
        Set<SettingsForm.Issue> issues = form.issues();
        showIssues(issues);
        if (!issues.isEmpty()) {
            return null;
        }
        int bandId = band.getCheckedRadioButtonId();
        LinkSettings.Band chosenBand = bandId == R.id.band_5ghz ? LinkSettings.Band.GHZ_5
                : bandId == R.id.band_2ghz ? LinkSettings.Band.GHZ_2 : LinkSettings.Band.AUTO;
        return form.toSettings(isBuiltIn() ? LinkSettings.WifiMode.BUILT_IN
                : LinkSettings.WifiMode.EXTERNAL, chosenBand, code);
    }

    private void showIssues(Set<SettingsForm.Issue> issues) {
        ERROR_VIEWS.forEach((issue, view) -> root.findViewById(view)
                .setVisibility(issues.contains(issue) ? View.VISIBLE : View.GONE));
    }

    private void renderWifiMode() {
        TextView help = root.findViewById(R.id.wifi_mode_help);
        if (isBuiltIn()) {
            help.setText(R.string.wifi_mode_built_in_help);
        } else if (SettingsStore.canCreateHiddenWifi()) {
            help.setText(R.string.wifi_mode_external_help);
        } else {
            help.setText(R.string.wifi_mode_external_only_help);
        }
        root.findViewById(R.id.band_section).setVisibility(isBuiltIn() ? View.VISIBLE : View.GONE);
    }

    private boolean isBuiltIn() {
        return wifiMode.getCheckedRadioButtonId() == R.id.wifi_mode_built_in;
    }

    private static String text(EditText field) {
        return field.getText().toString();
    }
}
