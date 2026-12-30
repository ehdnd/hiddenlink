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
import android.os.PowerManager;
import android.os.SystemClock;
import android.util.Log;

import java.io.IOException;
import java.net.SocketException;
import java.util.List;
import java.util.Objects;

/**
 * '연결 시작'부터 '연결 끊기'까지의 연결 한 번.
 * 숨김 Wi-Fi를 켜거나 에어드롭 통로를 기다리고, 엔진이 그 안에서 아이폰을 만나면 VPN을 연다. 모든 일은 link 스레드에서 한다.
 */
final class LinkSession implements HiddenAp.Listener, Engine.Listener {
    private static final String TAG = "HiddenLink";
    private static final int MTU = 8500;
    private static final String VPN_ADDRESS = "172.19.0.1";
    private static final String EMPTY_VPN_ADDRESS = "192.0.2.1"; // 문서에만 쓰는 주소라 어디에도 없다
    private static final long VPN_REGISTRATION_MS = 200;
    private static final long POLL_MS = 2_000;
    private static final long POLL_WITHOUT_WIFI_MS = 500;
    private static final int POLLS_WITHOUT_ADDRESS = 10; // 5초
    private static final long CODE_CHECK_MS = 6_000;
    private static final int AIR_PORT = 7891; // 쓸 수 없으면 엔진이 다른 것을 골라 알려 준다
    private static final long SCREEN_ON_MS = 20 * 60_000;

    private final LinkService service;
    private final WifiManager wifi;
    private final ConnectivityManager connectivity;
    private final Handler link;
    private final RestartBudget wifiRestarts = new RestartBudget();
    private final RestartBudget engineRestarts = new RestartBudget();
    private final AirPairing pairing; // 에어드롭 통로를 쓸 때만 있다
    private LinkSettings settings;
    private LinkStatus status = LinkStatus.STOPPED;

    private HiddenAp ap; // 이 앱이 숨김 Wi-Fi를 만들 때만 있다
    /** 숨김 Wi-Fi를 켜는 동안에만 여는 빈 VPN. {@link #clearWifiLabel} 참고. */
    private ParcelFileDescriptor emptyVpn;
    private AirLink airLink; // 에어드롭 통로를 쓸 때만 있다
    private boolean airOpen;
    private TrialWatch trial; // 에어드롭 통로를 쓸 때만 있다
    private PowerManager.WakeLock screen; // 에어드롭 통로를 쓸 때만 있다
    private boolean searching; // Wi-Fi가 처음으로 켜진 뒤부터 true
    private boolean used; // 그 Wi-Fi에 처음으로 주소가 붙은 뒤부터 true
    private int pollsWithoutAddress;
    private Engine engine; // 다시 실행하기를 기다리는 동안에는 null
    private boolean engineReady; // 엔진이 인사를 해 와서 메시지를 보낼 수 있다
    private SpeedMeter speedMeter;
    private PhoneState reportedPhone = PhoneState.IDLE;
    /** 처음 연결될 때 연 VPN. 쥐고 있는 동안에는 엔진이 죽어도 닫히지 않아 앱들이 다른 네트워크로 새지 않는다. */
    private ParcelFileDescriptor tun;
    private Network declaredVpn; // declareVpn이 이미 알린 네트워크
    private final Runnable showReportedPhone = () -> show(status.withPhone(reportedPhone));

    LinkSession(LinkService service, Handler link, LinkSettings settings,
                AirPairing pairing) {
        this.service = service;
        this.wifi = service.getSystemService(WifiManager.class);
        this.connectivity = service.getSystemService(ConnectivityManager.class);
        this.link = link;
        this.settings = settings;
        this.pairing = pairing;
    }

    void start() {
        if (settings.wifiMode() == LinkSettings.WifiMode.AIRDROP) {
            startAirLink();
        } else if (settings.wifiMode() == LinkSettings.WifiMode.EXTERNAL) {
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

    /** @param problem 연결이 멈춘 이유. 사용자가 끊거나 설정을 바꿨으면 null이다. */
    void close(Problem problem) {
        link.removeCallbacksAndMessages(this);
        if (ap != null) {
            ap.close();
        }
        if (airLink != null) {
            airLink.close();
        }
        closeVpn(emptyVpn);
        if (engine != null) {
            engine.stop();
            engine = null;
        }
        closeVpn(tun); // 엔진까지 끝나면 VPN이 닫힌다.
        if (screen != null) {
            screen.release();
        }
        if (trial != null) {
            trial.close(problem);
        }
    }

    /** 숨김 Wi-Fi를 켜지 못하고 끝난 것이 아니라 한 번이라도 쓸 수 있었는가. */
    boolean wasUsed() {
        return used;
    }

    /** 지금의 연결을 끊지 않고 {@link #apply}로 바꿀 수 있는 설정인가. */
    boolean canApply(LinkSettings other, AirPairing otherPairing) {
        return settings.usesSameWifi(other) && Objects.equals(pairing, otherPairing);
    }

    /** 켜져 있는 Wi-Fi는 그대로 두고 나머지 설정을 바꾼다. */
    void apply(LinkSettings changed) {
        keepScreenOn();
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
        ap = new HiddenAp(wifi, link, settings, this);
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

    // 에어드롭 통로

    @SuppressWarnings("deprecation") // 다른 앱(Quick Share)의 창이 위에 떠 있어도 켜 두는 방법은 이것뿐이다
    private void startAirLink() {
        // 이어져서 놓는 순간에 꺼지면 앱이 죽은 것처럼 보인다. 그때부터 탭에 정해 둔 시간만큼은 더 켜져 있게 한다.
        screen = service.getSystemService(PowerManager.class).newWakeLock(
                PowerManager.SCREEN_DIM_WAKE_LOCK | PowerManager.ON_AFTER_RELEASE, "hiddenlink:air");
        screen.setReferenceCounted(false);
        keepScreenOn();
        showAirLink();
        TrialLog log = new TrialLog(service.getFilesDir().toPath());
        trial = new TrialWatch(service, link, log);
        airLink = new AirLink(service, link, log, this::onAirLink);
        startSearching();
    }

    private void onAirLink(boolean isOpen) {
        airOpen = isOpen;
        keepScreenOn();
        showAirLink();
        if (!isOpen) {
            // 그 통로로 들어온 연결은 다시 쓸 수 없는데 엔진은 수십 초가 지나야 알아챈다. 처음부터 다시 기다리게 한다.
            showPhone(PhoneState.IDLE);
            if (engineReady) {
                listen();
            }
        }
    }

    /**
     * 아이폰을 기다리는 동안 탭의 화면을 켜 둔다. 화면이 꺼진 탭은 Quick Share로 다른 기기에 보이지 않을 수 있는데, 그동안 사용자는
     * 아이폰만 만진다. 이미 꺼진 화면을 켜지는 않는다.
     */
    private void keepScreenOn() {
        if (screen != null && !status.phoneFound()) {
            screen.acquire(SCREEN_ON_MS);
        }
    }

    private void listen() {
        engine.send(EngineProtocol.listen(AIR_PORT, pairing));
    }

    private void showAirLink() {
        boolean possible = TabNetworks.isWifiSwitchOn(service)
                && TabNetworks.isBluetoothSwitchOn(service);
        show(status.withWifi(airOpen ? LinkStatus.Wifi.AIR_OPEN
                : possible ? LinkStatus.Wifi.AIR_WAITING : LinkStatus.Wifi.AIR_OFF));
    }

    // 탭의 네트워크

    private void pollNetworks() {
        boolean onOtherWifi = TabNetworks.onOtherWifi(connectivity);
        if (airLink == null) {
            pollHotspot();
        } else {
            showAirLink();
            trial.checkSwitches(onOtherWifi);
        }
        show(status.withOtherWifi(onOtherWifi
                ? LinkStatus.OtherWifi.CONNECTED : LinkStatus.OtherWifi.NONE));
        if (status.vpn()) {
            declareVpn();
        }
        showSpeed();
        later(this::pollNetworks, airLink == null && status.nets().isEmpty()
                ? POLL_WITHOUT_WIFI_MS : POLL_MS);
        restartWifiWithoutAddress(); // 다시 켜기를 포기하면 세션이 닫히므로 맨 끝에 둔다.
    }

    /** 탭의 Wi-Fi가 생기거나 주소가 바뀌거나 사라지면 엔진에 알린다. */
    private void pollHotspot() {
        try {
            List<Net> nets = TabNetworks.find(connectivity);
            used |= !nets.isEmpty();
            if (!nets.equals(status.nets())) {
                if (ap == null && status.nets().isEmpty() && sharesInterface()) {
                    clearWifiLabel(); // 다른 핫스팟이 켜졌다. 이 앱의 숨김 Wi-Fi는 onWifiStarted에서 한다.
                }
                Log.i(TAG, "탭이 만든 Wi-Fi: " + nets);
                show(status.withNets(nets));
                if (engineReady) {
                    engine.send(EngineProtocol.nets(nets));
                }
            }
        } catch (SocketException e) {
            Log.w(TAG, "네트워크 인터페이스를 읽지 못함", e);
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
        speedMeter = new SpeedMeter();
        try {
            engine = new Engine(service.getApplicationInfo().nativeLibraryDir + "/libhlengine.so",
                    link, this);
        } catch (IOException e) {
            Log.e(TAG, "엔진을 실행하지 못함", e);
            if (trial != null) {
                trial.recordEngineEnd("실행하지 못함, " + e.getMessage());
            }
            restartEngine();
        }
    }

    @Override
    public void onEngineOutput(Engine sender, String line) {
        if (sender == engine && trial != null) {
            trial.recordOutput(line);
        }
    }

    @Override
    public void onEngineExit(Engine sender, int code) {
        if (sender != engine) {
            return;
        }
        if (trial != null) {
            trial.recordEngineEnd(String.valueOf(code));
        }
        restartEngine();
    }

    private void restartEngine() {
        engine = null;
        engineReady = false;
        if (airLink != null) {
            airLink.setPort(0);
        }
        reportedPhone = PhoneState.IDLE;
        show(status.withPhone(PhoneState.IDLE).withSpeed(SpeedMeter.Speed.ZERO));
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
        if (trial != null) {
            trial.record(event);
        }
        if (event instanceof EngineProtocol.Event.Hello) {
            engineReady = true;
            engine.send(EngineProtocol.config(settings));
            if (airLink == null) {
                engine.send(EngineProtocol.nets(status.nets()));
            } else {
                listen();
            }
            if (tun != null) {
                useVpn();
            }
        } else if (event instanceof EngineProtocol.Event.Listening listening) {
            airLink.setPort(listening.port());
        } else if (event instanceof EngineProtocol.Event.State state) {
            if (!state.hint().isEmpty()) {
                Log.i(TAG, "엔진 상태: " + state.hint());
            }
            showPhone(state.phone());
            if (reportedPhone.kind() == PhoneState.Kind.UP && tun == null) {
                openVpn();
            }
        } else if (event instanceof EngineProtocol.Event.Stats stats) {
            speedMeter.update(SystemClock.elapsedRealtime(), stats.up(), stats.down());
            showSpeed();
        } else if (event instanceof EngineProtocol.Event.Log entry) {
            Log.i(TAG, "엔진 " + entry.level() + ": " + entry.message());
            if (entry.message().startsWith("cannot listen")) {
                service.stopBecause(Problem.ENGINE_FAILED); // 아이폰이 들어올 곳이 없다.
            }
        }
    }

    // VPN

    private void openVpn() {
        try {
            VpnService.Builder builder = service.new Builder()
                    .setSession(service.getString(R.string.app_name))
                    .addAddress(VPN_ADDRESS, 30)
                    .addRoute("0.0.0.0", 0)
                    .addDnsServer(EngineProtocol.DNS_ADDRESS)
                    .setMtu(MTU)
                    .addDisallowedApplication(service.getPackageName())
                    // 정하지 않으면 시스템은 그때 붙어 있는 일반 Wi-Fi를 이 VPN의 바깥으로 보고, VPN으로 쓴 양을
                    // Wi-Fi 사용량에 넣는다. declareVpn이 나중에 바꿔도 VPN에 붙은 Wi-Fi 표시는 남는다.
                    .setUnderlyingNetworks(new Network[0]);
            if (airLink != null) {
                leaveOutLinkMaker(builder);
            }
            tun = builder.establish();
        } catch (PackageManager.NameNotFoundException | RuntimeException e) {
            Log.e(TAG, "VPN을 열지 못함", e);
            service.stopBecause(Problem.VPN_FAILED);
            return;
        }
        if (tun == null) {
            service.stopBecause(Problem.VPN_NEEDS_CONSENT);
            return;
        }
        if (trial != null) {
            trial.recordVpn();
        }
        useVpn();
        later(this::declareVpn, VPN_REGISTRATION_MS);
    }

    /** 통로를 여닫는 일만 하는 앱이라 인터넷이 필요 없고, 이 VPN을 보고 통로를 거둘지도 모른다. */
    private static void leaveOutLinkMaker(VpnService.Builder builder) {
        try {
            builder.addDisallowedApplication(AirLink.MAKER);
        } catch (PackageManager.NameNotFoundException e) {
            // 이 탭에는 없다.
        }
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

    private void showSpeed() {
        show(status.withSpeed(speedMeter.current(SystemClock.elapsedRealtime())));
    }

    private void show(LinkStatus next) {
        if (next.equals(status)) {
            return;
        }
        boolean wasFound = status.phoneFound();
        status = next;
        service.publish(next);
        if (screen != null && next.phoneFound()) {
            screen.release();
        } else if (wasFound) {
            keepScreenOn();
        }
    }

    private void later(Runnable task, long delayMs) {
        link.postDelayed(task, this, delayMs);
    }
}
