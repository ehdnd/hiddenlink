package app.hiddenlink.tab;

import android.net.ConnectivityManager;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.util.Log;

import java.net.Inet4Address;
import java.net.InterfaceAddress;
import java.net.NetworkInterface;
import java.net.SocketException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashSet;
import java.util.List;
import java.util.Set;

/** 지금 탭이 만들어 둔 Wi-Fi(또는 테더링)를 찾는다. */
final class TabNetworks {
    private static final String TAG = "HiddenLink";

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
        return ApInterfaces.select(candidates, upstreamInterfaces(connectivity));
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

    @SuppressWarnings("deprecation") // 콜백 방식으로는 이미 연결된 모든 네트워크를 한 번에 볼 수 없다.
    private static Set<String> upstreamInterfaces(ConnectivityManager connectivity) {
        Set<String> names = new HashSet<>();
        for (Network network : connectivity.getAllNetworks()) {
            LinkProperties link = connectivity.getLinkProperties(network);
            NetworkCapabilities capabilities = connectivity.getNetworkCapabilities(network);
            // Android 15부터는 탭이 직접 만든 Wi-Fi도 '로컬 네트워크'로 이 목록에 나올 수 있다.
            boolean madeByTab = capabilities != null && capabilities.hasCapability(
                    NetworkCapabilities.NET_CAPABILITY_LOCAL_NETWORK);
            if (link != null && link.getInterfaceName() != null && !madeByTab) {
                names.add(link.getInterfaceName());
            }
        }
        return names;
    }
}
