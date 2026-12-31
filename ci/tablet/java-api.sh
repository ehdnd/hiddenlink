#!/usr/bin/env bash
# 설치 파일이 부르는 시스템 메서드가 지원하는 가장 낮은 Android에도 있는지 본다. javac는 새 Android의 SDK와 PC의 JDK에서 찾으므로,
# 옛 Android에 없는 메서드를 불러도 빌드는 되고 기기에서 앱이 꺼진다.
# 사용법: ANDROID_HOME=... ci/tablet/java-api.sh <apk>
set -euo pipefail

# Android 10에는 없지만, 있는 판에서만 부르는 것. 새 이름이 나오면 정말 그렇게 부르는지 확인하고 더한다. 여기서는 이름만 보므로,
# 적어 둔 것을 판을 가리지 않고 부르는 잘못은 알아채지 못한다. 그것은 API 29 에뮬레이터에서 앱을 써 보는 시험이 맡는다.
guarded='
android.app.Notification$Builder.setForegroundServiceBehavior
android.net.NetworkCapabilities.getOwnerUid
android.net.nsd.NsdManager$ServiceInfoCallback
android.net.nsd.NsdManager.discoverServices
android.net.nsd.NsdManager.registerServiceInfoCallback
android.net.nsd.NsdManager.unregisterServiceInfoCallback
android.net.nsd.NsdServiceInfo.getHostAddresses
android.net.wifi.SoftApConfiguration
android.net.wifi.SoftApConfiguration.getWifiSsid
android.net.wifi.SoftApConfiguration.isHiddenSsid
android.net.wifi.WifiManager$LocalOnlyHotspotReservation.getSoftApConfiguration
android.net.wifi.WifiManager.isStaApConcurrencySupported
android.net.wifi.WifiManager.startLocalOnlyHotspotWithConfiguration
android.net.wifi.WifiSsid
android.net.wifi.WifiSsid.fromBytes
android.net.wifi.WifiSsid.getBytes
android.window.OnBackInvokedCallback
android.window.OnBackInvokedDispatcher
android.window.OnBackInvokedDispatcher.registerOnBackInvokedCallback
android.window.OnBackInvokedDispatcher.unregisterOnBackInvokedCallback
app.hiddenlink.tab.MainActivity.getOnBackInvokedDispatcher
java.io.InputStream.readAllBytes
'

tools=$(find "$ANDROID_HOME/build-tools" -path '*/lib/d8.jar' | sort -V | tail -1)
found=$(java -cp "$tools" com.android.tools.r8.tracereferences.TraceReferences --check \
    --lib "$ANDROID_HOME/platforms/android-29/android.jar" --source "$1" 2>&1 || true)
missing=$(sed -En 's/.*Missing (class|method [^ ]+|field [^ ]+) ([^ (]+).*/\2/p' <<<"$found" | sort -u)
if ! grep -q '^android\.' <<<"$missing"; then # 새 Android에서만 부르는 것은 늘 있다.
    echo "실패: 확인하지 못함"; head -20 <<<"$found"; exit 1
fi
unknown=$(grep -vxF -f <(grep . <<<"$guarded") <<<"$missing" || true)
if [ "$unknown" ]; then
    echo "실패: Android 10에 없는 것을 부름"; echo "$unknown"; exit 1
fi
echo "통과: Android 10에 없는 것은 적어 둔 것만 부름"
