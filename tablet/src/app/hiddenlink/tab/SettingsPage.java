package app.hiddenlink.tab;

import android.view.View;
import android.widget.CheckBox;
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
    private final CheckBox newPairing;

    SettingsPage(View root) {
        this.root = root;
        wifiMode = root.findViewById(R.id.wifi_mode);
        band = root.findViewById(R.id.band);
        ssid = root.findViewById(R.id.ssid);
        password = root.findViewById(R.id.password);
        port = root.findViewById(R.id.port);
        phoneAddress = root.findViewById(R.id.phone_address);
        dns = root.findViewById(R.id.dns);
        newPairing = root.findViewById(R.id.new_pairing);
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
        wifiMode.check(switch (settings.wifiMode()) {
            case BUILT_IN -> R.id.wifi_mode_built_in;
            case EXTERNAL -> R.id.wifi_mode_external;
            case AIRDROP -> R.id.wifi_mode_airdrop;
        });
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
        newPairing.setChecked(false);
        showIssues(Set.of());
        root.findViewById(R.id.settings_scroll).scrollTo(0, 0); // 지난번에 보던 자리가 남아 있다.
    }

    /** 잘못 적은 칸이 있으면 그 아래에 이유를 보여 주고 null을 돌려준다. */
    LinkSettings read(LinkSettings saved) {
        SettingsForm form = isOverAir() // 보이지 않는 칸에 잘못 적어 둔 것 때문에 막히지 않게 한다.
                ? new SettingsForm(saved.ssid(), saved.password(), String.valueOf(saved.port()),
                        saved.phoneAddress(), text(dns))
                : new SettingsForm(text(ssid), text(password), text(port), text(phoneAddress),
                        text(dns));
        Set<SettingsForm.Issue> issues = form.issues();
        showIssues(issues);
        if (!issues.isEmpty()) {
            return null;
        }
        int bandId = band.getCheckedRadioButtonId();
        LinkSettings.Band chosenBand = bandId == R.id.band_5ghz ? LinkSettings.Band.GHZ_5
                : bandId == R.id.band_2ghz ? LinkSettings.Band.GHZ_2 : LinkSettings.Band.AUTO;
        return form.toSettings(isBuiltIn() ? LinkSettings.WifiMode.BUILT_IN
                : isOverAir() ? LinkSettings.WifiMode.AIRDROP
                : LinkSettings.WifiMode.EXTERNAL, chosenBand, saved.code());
    }

    /** 에어드롭 통로로 짝을 지은 아이폰을 모두 물리려 하는가. */
    boolean wantsNewPairing() {
        return isOverAir() && newPairing.isChecked();
    }

    private void showIssues(Set<SettingsForm.Issue> issues) {
        ERROR_VIEWS.forEach((issue, view) -> root.findViewById(view)
                .setVisibility(issues.contains(issue) ? View.VISIBLE : View.GONE));
    }

    private void renderWifiMode() {
        TextView help = root.findViewById(R.id.wifi_mode_help);
        if (isBuiltIn()) {
            help.setText(R.string.wifi_mode_built_in_help);
        } else if (isOverAir()) {
            help.setText(R.string.wifi_mode_airdrop_help);
        } else if (SettingsStore.canCreateHiddenWifi()) {
            help.setText(R.string.wifi_mode_external_help);
        } else {
            help.setText(R.string.wifi_mode_external_only_help);
        }
        showSection(R.id.band_section, isBuiltIn());
        showSection(R.id.network_section, !isOverAir());
        showSection(R.id.address_section, !isOverAir());
        showSection(R.id.pairing_section, isOverAir());
    }

    private void showSection(int id, boolean show) {
        root.findViewById(id).setVisibility(show ? View.VISIBLE : View.GONE);
    }

    private boolean isBuiltIn() {
        return wifiMode.getCheckedRadioButtonId() == R.id.wifi_mode_built_in;
    }

    private boolean isOverAir() {
        return wifiMode.getCheckedRadioButtonId() == R.id.wifi_mode_airdrop;
    }

    private static String text(EditText field) {
        return field.getText().toString();
    }
}
