package app.hiddenlink.tab;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.os.Build;
import android.os.Process;
import android.provider.Settings;
import android.util.Log;

import java.net.Inet4Address;
import java.net.InterfaceAddress;
import java.net.NetworkInterface;
import java.net.SocketException;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashSet;
import java.util.List;
import java.util.Set;

/** 탭이 만들어 둔 Wi-Fi(또는 테더링)와 이 앱의 VPN을 찾는다. */
@SuppressWarnings("deprecation") // getAllNetworks를 대신하는 콜백으로는 지금 있는 네트워크를 한 번에 볼 수 없다.
final class TabNetworks {
    private static final String TAG = "HiddenLink";

    static String seen = "";

    private TabNetworks() {
    }

    static List<Net> find(ConnectivityManager connectivity) throws SocketException {
        List<ApInterfaces.Candidate> candidates = new ArrayList<>();
        for (NetworkInterface nif : Collections.list(NetworkInterface.getNetworkInterfaces())) {
            try {
                addAddresses(nif, candidates);
            } catch (SocketException e) {
                Log.i(TAG, "읽는 사이에 사라진 인터페이스: " + nif.getName());
            }
        }
        Set<String> upstream = upstreamInterfaces(connectivity);
        seen = candidates + " upstream=" + upstream;
        return ApInterfaces.select(candidates, upstream);
    }

    private static void addAddresses(NetworkInterface nif, List<ApInterfaces.Candidate> candidates)
            throws SocketException {
        for (InterfaceAddress address : nif.getInterfaceAddresses()) {
            if (address.getAddress() instanceof Inet4Address ipv4) {
                candidates.add(new ApInterfaces.Candidate(nif.getName(), nif.isUp(),
                        nif.isLoopback(), nif.isPointToPoint(), ipv4.getHostAddress(),
                        ipv4.isSiteLocalAddress(), address.getNetworkPrefixLength()));
            }
        }
    }

    /** 탭이 붙어 있는 일반 Wi-Fi. 탭이 직접 만든 Wi-Fi는 치지 않는다. */
    private static List<Network> otherWifis(ConnectivityManager connectivity) {
        List<Network> found = new ArrayList<>();
        for (Network network : connectivity.getAllNetworks()) {
            NetworkCapabilities capabilities = connectivity.getNetworkCapabilities(network);
            if (capabilities != null && !madeByTab(capabilities)
                    && capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
                    && !capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
                found.add(network);
            }
        }
        return found;
    }

    /** 탭이 공유기 같은 일반 Wi-Fi에도 붙어 있는가. */
    static boolean onOtherWifi(ConnectivityManager connectivity) {
        return !otherWifis(connectivity).isEmpty();
    }

    /**
     * 탭의 Wi-Fi 스위치가 켜져 있는가. 숨김 Wi-Fi가 일반 Wi-Fi의 자리를 쓰는 동안 WifiManager는 꺼졌다고 답하므로 설정을 읽는다.
     */
    static boolean isWifiSwitchOn(Context context) {
        int state = Settings.Global.getInt(context.getContentResolver(), Settings.Global.WIFI_ON, 0);
        return state == 1 || state == 2; // 2는 비행기 모드에서 켠 것이다.
    }

    /** 탭이 붙어 있는 일반 Wi-Fi가 아이폰의 개인용 핫스팟 하나뿐인가. */
    static boolean onIphoneHotspot(ConnectivityManager connectivity) {
        List<Network> wifis = otherWifis(connectivity);
        LinkProperties link = wifis.size() == 1 ? connectivity.getLinkProperties(wifis.get(0)) : null;
        return link != null && link.getLinkAddresses().stream().anyMatch(address ->
                Ipv4.isIphoneHotspot(address.getAddress().getHostAddress(), address.getPrefixLength()));
    }

    /** 다른 앱이 VPN을 켜 두었는가. */
    static boolean isOtherVpnOn(ConnectivityManager connectivity) {
        return Arrays.stream(connectivity.getAllNetworks())
                .anyMatch(network -> isOtherVpn(connectivity, network));
    }

    /** 다른 앱의 VPN이 이 앱의 통신까지 가져가는가. */
    static boolean isBehindOtherVpn(ConnectivityManager connectivity) {
        Network active = connectivity.getActiveNetwork();
        return active != null && isOtherVpn(connectivity, active);
    }

    private static boolean isOtherVpn(ConnectivityManager connectivity, Network network) {
        NetworkCapabilities capabilities = connectivity.getNetworkCapabilities(network);
        if (capabilities == null || !capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
            return false;
        }
        // 이 앱이 방금 닫은 빈 VPN도 잠깐 남아 있다. 주인을 알 수 없는 Android 10에서는 빈 VPN을 열지 않는다.
        return Build.VERSION.SDK_INT < Build.VERSION_CODES.R
                || capabilities.getOwnerUid() != Process.myUid();
    }

    /** 탭 쪽 주소가 {@code address}인 VPN. 방금 열어서 아직 시스템에 등록되지 않았으면 null이다. */
    static Network findVpn(ConnectivityManager connectivity, String address) {
        for (Network network : connectivity.getAllNetworks()) {
            LinkProperties link = connectivity.getLinkProperties(network);
            if (link == null) {
                continue; // 목록을 읽는 사이에 사라졌다.
            }
            for (LinkAddress own : link.getLinkAddresses()) {
                if (address.equals(own.getAddress().getHostAddress())) {
                    return network;
                }
            }
        }
        return null;
    }

    private static Set<String> upstreamInterfaces(ConnectivityManager connectivity) {
        Set<String> names = new HashSet<>();
        for (Network network : connectivity.getAllNetworks()) {
            LinkProperties link = connectivity.getLinkProperties(network);
            NetworkCapabilities capabilities = connectivity.getNetworkCapabilities(network);
            if (link != null && link.getInterfaceName() != null
                    && !(capabilities != null && madeByTab(capabilities))) {
                names.add(link.getInterfaceName());
            }
        }
        return names;
    }

    /** Android 15부터는 탭이 직접 만든 Wi-Fi도 '로컬 네트워크'로 시스템의 목록에 나올 수 있다. */
    private static boolean madeByTab(NetworkCapabilities capabilities) {
        return capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_LOCAL_NETWORK);
    }
}
