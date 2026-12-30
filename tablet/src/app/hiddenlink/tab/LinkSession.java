package app.hiddenlink.tab;

import android.Manifest;
import android.content.pm.PackageManager;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.VpnService;
import android.net.wifi.WifiManager;
import android.os.Build;
import android.os.Handler;
import android.os.ParcelFileDescriptor;
import android.os.SystemClock;
import android.util.Log;

import java.io.IOException;
import java.net.SocketException;
import java.util.List;

/**
 * '연결 시작'부터 '연결 끊기'까지의 연결 한 번.
 * 숨김 Wi-Fi를 켜고, 엔진이 그 안에서 아이폰을 찾으면 VPN을 연다. 모든 일은 link 스레드에서 한다.
 */
final class LinkSession implements HiddenAp.Listener, Engine.Listener {
    private static final String TAG = "HiddenLink";
    private static final int MTU = 8500;
    private static final String VPN_ADDRESS = "172.19.0.1";
    private static final String EMPTY_VPN_ADDRESS = "192.0.2.1"; // 문서에만 쓰는 주소라 어디에도 없다
    private static final long VPN_REGISTRATION_MS = 200;
    private static final long OTHER_VPN_MS = 3_000;
    private static final long POLL_MS = 2_000;
    private static final long POLL_WITHOUT_WIFI_MS = 500;
    private static final int POLLS_WITHOUT_ADDRESS = 10; // 5초
    private static final long CODE_CHECK_MS = 6_000;

    private final LinkService service;
    private final WifiManager wifi;
    private final ConnectivityManager connectivity;
    private final Handler link;
    private final RestartBudget wifiRestarts = new RestartBudget();
    private final TrafficMeter meter;
    private final RestartBudget engineRestarts = new RestartBudget();
    private LinkSettings settings;
    private LinkStatus status = LinkStatus.STOPPED;

    private HiddenAp ap; // 다른 핫스팟을 쓰면 null
    /** 숨김 Wi-Fi를 켜는 동안에만 여는 빈 VPN. {@link #clearWifiLabel} 참고. */
    private ParcelFileDescriptor emptyVpn;
    private boolean searching; // Wi-Fi가 처음으로 켜진 뒤부터 true
    private boolean used; // 그 Wi-Fi에 처음으로 주소가 붙은 뒤부터 true
    private int pollsWithoutAddress;
    private long lookedAt;
    private Engine engine; // 다시 실행하기를 기다리는 동안에는 null
    private boolean engineReady; // 엔진이 인사를 해 와서 메시지를 보낼 수 있다
    private PhoneState reportedPhone = PhoneState.IDLE;
    /** 처음 연결될 때 연 VPN. 쥐고 있는 동안에는 엔진이 죽어도 닫히지 않아 앱들이 다른 네트워크로 새지 않는다. */
    private ParcelFileDescriptor tun;
    private Network declaredVpn; // declareVpn이 이미 알린 네트워크
    private long behindOtherVpnSince; // 다른 VPN에 가려져 있지 않으면 0
    private final Runnable showReportedPhone = () -> show(status.withPhone(reportedPhone));

    LinkSession(LinkService service, Handler link, LinkSettings settings, TrafficMeter meter) {
        this.service = service;
        this.wifi = service.getSystemService(WifiManager.class);
        this.connectivity = service.getSystemService(ConnectivityManager.class);
        this.link = link;
        this.settings = settings;
        this.meter = meter;
    }

    void start() {
        if (settings.wifiMode() == LinkSettings.WifiMode.EXTERNAL) {
            show(status.withWifi(LinkStatus.Wifi.EXTERNAL));
            startSearching();
        } else if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            service.stopBecause(Problem.WIFI_UNSUPPORTED);
        } else if (service.checkSelfPermission(Manifest.permission.NEARBY_WIFI_DEVICES)
                != PackageManager.PERMISSION_GRANTED) {
            service.stopBecause(Problem.WIFI_NEEDS_PERMISSION);
        } else if (SystemPermission.isMissing(service)) {
            service.stopBecause(Problem.WIFI_NEEDS_SYSTEM_PERMISSION);
        } else {
            startWifi();
        }
    }

    void close() {
        link.removeCallbacksAndMessages(this);
        if (ap != null) {
            ap.close();
        }
        closeVpn(emptyVpn);
        if (engine != null) {
            engine.stop();
            engine = null;
        }
        closeVpn(tun); // 엔진까지 끝나면 VPN이 닫힌다.
    }

    /** 숨김 Wi-Fi를 켜지 못하고 끝난 것이 아니라 한 번이라도 쓸 수 있었는가. */
    boolean wasUsed() {
        return used;
    }

    /** 탭의 앱들이 쓰는 VPN을 열었는가. */
    boolean hasVpn() {
        return tun != null;
    }

    boolean usesSameWifi(LinkSettings other) {
        return settings.usesSameWifi(other);
    }

    /** 켜져 있는 Wi-Fi는 그대로 두고 나머지 설정을 바꾼다. */
    void apply(LinkSettings changed) {
        boolean codeWasWrong = reportedPhone.kind() == PhoneState.Kind.AUTH_FAILED;
        if (changed.equals(settings) && !codeWasWrong) {
            return;
        }
        settings = changed;
        if (engineReady) {
            engine.send(EngineProtocol.config(settings));
        }
        if (codeWasWrong) {
            show(status.withPhone(reportedPhone.checkingCode()));
            link.removeCallbacks(showReportedPhone);
            later(showReportedPhone, CODE_CHECK_MS); // 그때까지 답이 없으면 그만 기다린다.
        }
    }

    // 숨김 Wi-Fi

    private void startWifi() {
        show(status.withWifi(LinkStatus.Wifi.STARTING));
        if (sharesInterface() && tun == null && emptyVpn == null) {
            openEmptyVpn();
        }
        ap = new HiddenAp(service, wifi, link, settings, this);
        ap.start();
    }

    @Override
    public void onWifiStarted() {
        if (sharesInterface()) {
            clearWifiLabel();
        }
        show(status.withWifi(LinkStatus.Wifi.HIDDEN));
        if (!searching) {
            startSearching();
        }
    }

    @Override
    public void onWifiFailed(Problem problem) {
        if (!searching || problem == Problem.WIFI_NAME_VISIBLE) {
            service.stopBecause(problem);
        } else {
            restartWifi(problem);
        }
    }

    @Override
    public void onWifiStopped() {
        restartWifi(Problem.WIFI_STOPPED);
    }

    private void restartWifi(Problem problem) {
        ap.close();
        long delay = wifiRestarts.nextDelay(SystemClock.elapsedRealtime());
        if (delay == RestartBudget.GIVE_UP) {
            service.stopBecause(problem);
            return;
        }
        show(status.withWifi(LinkStatus.Wifi.STARTING));
        later(this::startWifi, delay);
    }

    /** 일반 Wi-Fi와 숨김 Wi-Fi를 함께 켤 수 없는 기기는 같은 인터페이스(wlan0)를 번갈아 쓴다. */
    private boolean sharesInterface() {
        return !wifi.isStaApConcurrencySupported();
    }

    /**
     * 시스템이 어느 인터페이스가 일반 Wi-Fi인지 다시 적게 한다. 사용량을 세는 쪽은 네트워크가 새로 생기거나 바뀔 때에만 이것을 다시
     * 적는다. 그래서 일반 Wi-Fi가 쓰던 인터페이스에 숨김 Wi-Fi가 켜지면, 그리로 오가는 양이 전에 붙었던 Wi-Fi의 사용량에 들어간다.
     * VPN이 닫히거나 그 바깥 네트워크가 바뀌면 다시 적는다.
     */
    private void clearWifiLabel() {
        if (emptyVpn != null) {
            closeVpn(emptyVpn);
            emptyVpn = null;
        } else if (tun != null) {
            service.setUnderlyingNetworks(new Network[0]);
            declaredVpn = null;
            declareVpn();
        }
    }

    /** 켜기 전에 열면 그때 한 번, 켠 뒤에 닫으면 또 한 번 다시 적는다. 이 앱에만 걸리고 아무것도 지나가지 않는다. */
    private void openEmptyVpn() {
        try {
            emptyVpn = service.new Builder()
                    .setSession(service.getString(R.string.app_name))
                    .addAddress(EMPTY_VPN_ADDRESS, 32)
                    .addAllowedApplication(service.getPackageName())
                    .setUnderlyingNetworks(new Network[0])
                    .establish();
        } catch (PackageManager.NameNotFoundException | RuntimeException e) {
            Log.w(TAG, "빈 VPN을 열지 못함", e); // 사용량이 조금 남을 뿐 연결에는 지장이 없다.
        }
    }

    /** 탭의 Wi-Fi가 생기거나 주소가 바뀌거나 사라지면 엔진에 알린다. */
    private void pollNetworks() {
        try {
            long now = SystemClock.elapsedRealtime();
            if (lookedAt != 0 && now - lookedAt > 3_000) {
                Log.i("HLgap", "아무것도 살피지 않은 시간 " + (now - lookedAt));
            }
            lookedAt = now;
            List<Net> found = TabNetworks.find(connectivity);
            Log.i("HLpoll", status.wifi() + " " + found + " empty=" + pollsWithoutAddress + " | " + TabNetworks.seen);
            List<Net> nets = ap == null ? found : ap.own(found);
            used |= !nets.isEmpty();
            if (!nets.equals(status.nets())) {
                if (ap == null && status.nets().isEmpty() && sharesInterface()) {
                    clearWifiLabel(); // 다른 핫스팟이 켜졌다. 이 앱의 숨김 Wi-Fi는 onWifiStarted에서 한다.
                }
                show(status.withNets(nets));
                if (engineReady) {
                    engine.send(EngineProtocol.nets(nets));
                }
            }
        } catch (SocketException e) {
            Log.w(TAG, "네트워크 인터페이스를 읽지 못함", e);
        }
        show(status.withOtherWifi(TabNetworks.onOtherWifi(connectivity)
                ? LinkStatus.OtherWifi.CONNECTED : LinkStatus.OtherWifi.NONE));
        if (status.vpn()) {
            declareVpn();
        }
        showTraffic();
        later(this::pollNetworks, status.nets().isEmpty() ? POLL_WITHOUT_WIFI_MS : POLL_MS);
        if (!giveWayToOtherVpn()) {
            restartWifiWithoutAddress(); // 둘 다 세션을 닫을 수 있으므로 맨 끝에 둔다.
        }
    }

    /**
     * 켜졌다는 숨김 Wi-Fi에 주소가 없으면 다시 켠다. 일반 Wi-Fi가 쓰던 인터페이스를 숨김 Wi-Fi가 넘겨받을 때, 시스템이 일반
     * Wi-Fi의 주소를 뒤늦게 지우면서 방금 붙인 주소까지 지우는 일이 있다. 그러면 아이폰이 붙지 못한다.
     */
    private void restartWifiWithoutAddress() {
        if (status.wifi() != LinkStatus.Wifi.HIDDEN || !status.nets().isEmpty()) {
            pollsWithoutAddress = 0;
        } else if (++pollsWithoutAddress == POLLS_WITHOUT_ADDRESS) {
            Log.w(TAG, "숨김 Wi-Fi에 주소가 없어 다시 켬");
            restartWifi(Problem.WIFI_START_FAILED);
        }
    }

    // 엔진

    private void startSearching() {
        searching = true;
        startEngine();
        pollNetworks();
    }

    private void startEngine() {
        try {
            engine = new Engine(service.getApplicationInfo().nativeLibraryDir + "/libhlengine.so",
                    link, this);
        } catch (IOException e) {
            Log.e(TAG, "엔진을 실행하지 못함", e);
            restartEngine();
        }
    }

    @Override
    public void onEngineExit(Engine sender) {
        if (sender == engine) {
            restartEngine();
        }
    }

    private void restartEngine() {
        engine = null;
        engineReady = false;
        reportedPhone = PhoneState.IDLE;
        meter.restart();
        show(status.withPhone(PhoneState.IDLE));
        showTraffic();
        long delay = engineRestarts.nextDelay(SystemClock.elapsedRealtime());
        if (delay == RestartBudget.GIVE_UP) {
            service.stopBecause(Problem.ENGINE_FAILED);
        } else {
            later(this::startEngine, delay);
        }
    }

    @Override
    public void onEngineEvent(Engine sender, EngineProtocol.Event event) {
        if (sender != engine) {
            return;
        }
        if (event instanceof EngineProtocol.Event.Hello) {
            engineReady = true;
            engine.send(EngineProtocol.config(settings));
            engine.send(EngineProtocol.nets(status.nets()));
            if (tun != null) {
                useVpn();
            }
        } else if (event instanceof EngineProtocol.Event.State state) {
            if (!state.hint().isEmpty()) {
                Log.i(TAG, "엔진 상태: " + state.hint());
            }
            showPhone(state.phone());
            if (reportedPhone.kind() == PhoneState.Kind.UP && tun == null) {
                openVpn();
            }
        } else if (event instanceof EngineProtocol.Event.Stats stats) {
            meter.update(SystemClock.elapsedRealtime(), stats.up(), stats.down());
            showTraffic();
        } else if (event instanceof EngineProtocol.Event.Log entry) {
            Log.i(TAG, "엔진 " + entry.level() + ": " + entry.message());
        }
    }

    // VPN

    /**
     * 아이폰을 기다리는 동안 다른 앱이 이 앱의 통신까지 가져가는 VPN을 켰으면 끝낸다. 그대로 두면 아이폰에 닿지 못하면서
     * 아이폰을 찾는 신호만 그 VPN으로 나간다. 시작할 때 밀어낸 VPN도 잠깐 남아 있으므로 조금 지켜본다.
     */
    private boolean giveWayToOtherVpn() {
        if (tun != null || !TabNetworks.isBehindOtherVpn(connectivity)) {
            behindOtherVpnSince = 0;
            return false;
        }
        long now = SystemClock.elapsedRealtime();
        if (behindOtherVpnSince == 0) {
            behindOtherVpnSince = now;
        }
        if (now - behindOtherVpnSince < OTHER_VPN_MS) {
            return false;
        }
        service.stopBecause(Problem.VPN_OTHER_ON);
        return true;
    }

    private void openVpn() {
        boolean otherVpnOn = false;
        try {
            VpnService.Builder vpn = service.new Builder()
                    .setSession(service.getString(R.string.app_name))
                    .addAddress(VPN_ADDRESS, 30)
                    .addRoute("0.0.0.0", 0)
                    .addDnsServer(EngineProtocol.DNS_ADDRESS)
                    .setMtu(MTU)
                    .addDisallowedApplication(service.getPackageName())
                    // 정하지 않으면 시스템은 그때 붙어 있는 일반 Wi-Fi를 이 VPN의 바깥으로 보고, VPN으로 쓴 양을
                    // Wi-Fi 사용량에 넣는다. declareVpn이 나중에 바꿔도 VPN에 붙은 Wi-Fi 표시는 남는다.
                    .setUnderlyingNetworks(new Network[0]);
            tun = vpn.establish();
            if (tun == null) { // 시작을 누른 뒤에 다른 앱이 VPN 자리를 가져갔다.
                otherVpnOn = TabNetworks.isOtherVpnOn(connectivity);
                if (!otherVpnOn && VpnService.prepare(service) == null) {
                    tun = vpn.establish(); // 그 앱의 VPN은 꺼져 있고 허락은 남아 있어 자리를 되찾았다.
                }
            }
        } catch (PackageManager.NameNotFoundException | RuntimeException e) {
            Log.e(TAG, "VPN을 열지 못함", e);
            service.stopBecause(Problem.VPN_FAILED);
            return;
        }
        if (tun == null) {
            service.stopBecause(otherVpnOn ? Problem.VPN_OTHER_ON : Problem.VPN_NEEDS_CONSENT);
            return;
        }
        useVpn();
        later(this::declareVpn, VPN_REGISTRATION_MS);
    }

    private void useVpn() {
        engine.sendTun(tun, MTU);
        show(status.withVpn(true));
    }

    private static void closeVpn(ParcelFileDescriptor vpn) {
        try {
            if (vpn != null) {
                vpn.close();
            }
        } catch (IOException e) {
            Log.w(TAG, "VPN을 닫지 못함", e);
        }
    }

    /**
     * VPN 자신을 VPN이 쓰는 바깥 네트워크로 알린다. 인터넷이 되는지를 옛 방식(getActiveNetworkInfo)으로
     * 묻는 앱에 시스템은 VPN이 아니라 그 바깥 네트워크로 답하는데, 이 탭에는 다른 네트워크가 없어서
     * 알리지 않으면 그런 앱은 인터넷이 끊긴 줄 안다.
     */
    private void declareVpn() {
        Network vpn = TabNetworks.findVpn(connectivity, VPN_ADDRESS);
        if (vpn != null && !vpn.equals(declaredVpn)
                && service.setUnderlyingNetworks(new Network[] {vpn})) {
            declaredVpn = vpn;
        }
    }

    // 상태

    private void showPhone(PhoneState reported) {
        reportedPhone = reported;
        // 새 코드를 받은 엔진은 처음부터 다시 찾는다. 그동안에는 '확인하는 중'을 그대로 보여 준다.
        boolean stillChecking = status.phone().kind() == PhoneState.Kind.CHECKING_CODE
                && reported.kind() == PhoneState.Kind.SEARCHING;
        if (!stillChecking) {
            show(status.withPhone(reported));
        }
    }

    private void showTraffic() {
        show(status.withTraffic(meter.current(SystemClock.elapsedRealtime())));
    }

    private void show(LinkStatus next) {
        if (!next.equals(status)) {
            status = next;
            service.publish(next);
        }
    }

    private void later(Runnable task, long delayMs) {
        link.postDelayed(task, this, delayMs);
    }
}
