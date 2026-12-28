package app.hiddenlink.tab;

import android.content.Context;
import android.graphics.drawable.BitmapDrawable;
import android.view.View;
import android.widget.Button;
import android.widget.ImageView;
import android.widget.TextView;
import android.widget.ToggleButton;

import java.util.function.Consumer;

/** 첫 화면: 지금 상태와 할 일, 시작 버튼, 세 단계 카드, 그리고 지금 단계에 맞는 안내 카드. */
final class MainPage {
    private final Context context;
    private final Consumer<Advice.Action> onAction;
    private final TextView headline;
    private final TextView guide;
    private final Button action;
    private final View otherWifi;
    private final TextView otherWifiTitle;
    private final TextView otherWifiGuide;
    private final Button startStop;
    private final StepCard wifi;
    private final StepCard phone;
    private final StepCard internet;
    private final View howTo;
    private final View join;
    private final View air;
    private final View tips;
    private final View copyTrialLog;
    private final ImageView qr;
    private final ImageView airQr;
    private final TextView networkName;
    private final TextView networkPassword;
    private final ToggleButton manualIpToggle;
    private final View manualIp;
    private final TextView manualIpAddress;
    private final TextView manualIpMask;
    private Advice shownAdvice;
    private Advice shownOtherWifi;

    MainPage(View root, Runnable onStartStop, Consumer<Advice.Action> onAction) {
        this.context = root.getContext();
        this.onAction = onAction;
        headline = root.findViewById(R.id.headline);
        guide = root.findViewById(R.id.guide);
        action = root.findViewById(R.id.advice_action);
        otherWifi = root.findViewById(R.id.other_wifi);
        otherWifiTitle = root.findViewById(R.id.other_wifi_title);
        otherWifiGuide = root.findViewById(R.id.other_wifi_guide);
        root.findViewById(R.id.open_wifi_settings).setOnClickListener(v ->
                onAction.accept(Advice.Action.OPEN_WIFI_SETTINGS));
        startStop = root.findViewById(R.id.start_stop);
        startStop.setOnClickListener(v -> onStartStop.run());
        wifi = new StepCard(root.findViewById(R.id.step_wifi), 1, R.string.step_wifi);
        phone = new StepCard(root.findViewById(R.id.step_phone), 2, R.string.step_phone);
        internet = new StepCard(root.findViewById(R.id.step_internet), 3, R.string.step_internet);
        howTo = root.findViewById(R.id.how_to);
        join = root.findViewById(R.id.join);
        air = root.findViewById(R.id.air);
        tips = root.findViewById(R.id.tips);
        copyTrialLog = root.findViewById(R.id.copy_trial_log);
        qr = root.findViewById(R.id.qr);
        airQr = root.findViewById(R.id.air_qr);
        networkName = root.findViewById(R.id.network_name);
        networkPassword = root.findViewById(R.id.network_password);
        manualIpToggle = root.findViewById(R.id.manual_ip_toggle);
        manualIp = root.findViewById(R.id.manual_ip);
        manualIpAddress = root.findViewById(R.id.manual_ip_address);
        manualIpMask = root.findViewById(R.id.manual_ip_mask);
        manualIpToggle.setOnCheckedChangeListener((button, checked) ->
                manualIp.setVisibility(checked ? View.VISIBLE : View.GONE));
    }

    /** @param pairing 에어드롭 통로로 이을 때 쓰는 것. 다른 방식이면 null이다. */
    void render(LinkStatus status, LinkSettings settings, AirPairing pairing) {
        renderAdvice(Advice.of(status), status.running());
        renderOtherWifi(Advice.of(status.otherWifi()));
        wifi.setTitle(pairing == null ? R.string.step_wifi : R.string.step_air);
        wifi.show(status.wifiStep(), wifiText(status), wifiDetail(status, settings));
        phone.show(status.phoneStep(), phoneText(status), status.phone().address());
        internet.show(status.internetStep(), internetText(status), internetDetail(status));
        View card = status.phoneFound() ? tips : pairing != null ? air
                : status.running() ? join : howTo;
        for (View each : new View[] {howTo, join, air, tips}) {
            each.setVisibility(each == card ? View.VISIBLE : View.GONE);
        }
        if (card == join) {
            renderJoin(status, settings);
        } else if (card == air) {
            showQr(airQr, pairing.qrText());
        }
        copyTrialLog.setVisibility(pairing == null ? View.GONE : View.VISIBLE);
    }

    private void renderAdvice(Advice advice, boolean running) {
        startStop.setText(running ? R.string.stop : R.string.start);
        // 지금 눌러야 할 버튼 하나만 색을 채우고 나머지는 테두리만 그린다.
        startStop.setActivated(running || advice.actionFirst());
        action.setActivated(!advice.actionFirst());
        if (advice.equals(shownAdvice)) {
            return; // 같은 글을 다시 넣으면 화면 낭독기가 되풀이해 읽는다.
        }
        shownAdvice = advice;
        headline.setText(advice.title());
        guide.setText(advice.guide());
        int label = switch (advice.action()) {
            case NONE -> 0;
            case ENTER_CODE -> R.string.enter_code;
            case OPEN_HOTSPOT_SETTINGS -> R.string.open_hotspot_settings;
            case OPEN_APP_PERMISSIONS -> R.string.open_app_permissions;
            case OPEN_VPN_SETTINGS -> R.string.open_vpn_settings;
            case OPEN_OUR_SETTINGS -> R.string.open_our_settings;
            case GET_SYSTEM_PERMISSION -> R.string.get_system_permission;
            case OPEN_WIFI_SETTINGS -> R.string.open_wifi_settings;
            case OPEN_SHARE_WINDOW -> R.string.open_share_window;
        };
        action.setVisibility(label == 0 ? View.GONE : View.VISIBLE);
        if (label != 0) {
            action.setText(label);
            action.setOnClickListener(v -> onAction.accept(advice.action()));
        }
    }

    private void renderOtherWifi(Advice advice) {
        otherWifi.setVisibility(advice == null ? View.GONE : View.VISIBLE);
        if (advice != null && !advice.equals(shownOtherWifi)) {
            otherWifiTitle.setText(advice.title());
            otherWifiGuide.setText(advice.guide());
        }
        shownOtherWifi = advice;
    }

    private static int wifiText(LinkStatus status) {
        return switch (status.wifiStep()) {
            case OFF -> R.string.step_off;
            case WORKING -> status.overAir()
                    ? R.string.step_air_waiting : R.string.step_wifi_starting;
            case NEEDS_USER -> status.overAir()
                    ? R.string.step_air_off : R.string.step_hotspot_off;
            case DONE -> status.overAir() ? R.string.step_air_open
                    : status.wifi() == LinkStatus.Wifi.HIDDEN
                    ? R.string.step_wifi_hidden : R.string.step_wifi_external;
        };
    }

    private String wifiDetail(LinkStatus status, LinkSettings settings) {
        if (status.wifiStep() != LinkStatus.Step.DONE || status.overAir()) {
            return "";
        }
        return status.wifi() == LinkStatus.Wifi.HIDDEN
                ? context.getString(R.string.step_wifi_hidden_detail, settings.ssid(),
                        settings.password())
                : context.getString(R.string.step_wifi_external_detail);
    }

    private static int phoneText(LinkStatus status) {
        return switch (status.headline()) {
            case STOPPED, FAILED, WIFI_STARTING, HOTSPOT_OFF, AIR_OFF, AIR_WAITING ->
                    R.string.step_waiting;
            case SEARCHING -> R.string.step_phone_searching;
            case LOST -> R.string.step_phone_lost;
            case CODE_NEEDED -> R.string.step_phone_code_needed;
            case CHECKING_CODE -> R.string.step_phone_checking_code;
            case NO_CELLULAR -> R.string.step_phone_no_cellular;
            case CONNECTING, CONNECTED -> R.string.step_phone_found;
        };
    }

    private static int internetText(LinkStatus status) {
        return switch (status.internetStep()) {
            case WORKING -> R.string.step_internet_connecting;
            case DONE -> R.string.step_internet_connected;
            case OFF, NEEDS_USER -> R.string.step_waiting;
        };
    }

    private String internetDetail(LinkStatus status) {
        if (status.internetStep() != LinkStatus.Step.DONE) {
            return "";
        }
        String speed = context.getString(R.string.speed, SpeedMeter.format(status.speed().down()),
                SpeedMeter.format(status.speed().up()));
        return speed + "\n" + context.getString(status.phone().udp()
                ? R.string.udp_available : R.string.udp_unavailable);
    }

    private void renderJoin(LinkStatus status, LinkSettings settings) {
        showQr(qr, WifiQr.hiddenNetwork(settings.ssid(), settings.password()));
        networkName.setText(settings.ssid());
        networkPassword.setText(settings.password());

        boolean addressKnown = !status.nets().isEmpty();
        manualIpToggle.setVisibility(addressKnown ? View.VISIBLE : View.GONE);
        manualIp.setVisibility(addressKnown && manualIpToggle.isChecked()
                ? View.VISIBLE : View.GONE);
        if (addressKnown) {
            ManualIp values = ManualIp.forNetwork(status.nets().get(0));
            manualIpAddress.setText(values.address());
            manualIpMask.setText(values.mask());
        }
    }

    private void showQr(ImageView view, String text) {
        if (!text.equals(view.getTag())) {
            view.setTag(text);
            BitmapDrawable image = new BitmapDrawable(context.getResources(), QrCode.render(text));
            image.setFilterBitmap(false);
            view.setImageDrawable(image);
        }
    }
}
