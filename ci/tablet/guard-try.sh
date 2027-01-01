#!/usr/bin/env bash
# 실험: 아이폰 핫스팟에 붙은 동안 다른 앱을 막은 채로 권한을 받을 수 있는가, 그동안 다른 앱은 얼마나 쓰는가,
# 두 앱이 따로 페어링하면 먼저 한 페어링이 남는가. 이 실험판의 앱은 에뮬레이터의 Wi-Fi(10.0.2.x)를 아이폰 핫스팟으로 본다.
set -uo pipefail
FUNCTIONS="${RUNNER_TEMP:-/tmp}/functions.sh" # goes to the folder of this script itself
sed '/^echo "\$(adb shell getprop ro.build.fingerprint)/,$d' "$(dirname "$0")/run.sh" >"$FUNCTIONS"
# shellcheck disable=SC1090
. "$FUNCTIONS" "$@"

guard() { adb shell ip -4 -o addr show up | grep ' 192\.0\.2\.1' >/dev/null; }
is_guarded() { guard && echo '막혀 있음' || echo '풀려 있음'; }
rejoin() { adb shell cmd wifi connect-network AndroidWifi open >/dev/null; wait_for 40 on_wifi; }
now() { adb shell date +%H:%M:%S.%N | cut -c1-12; }
timeline() { # <초>: 마지막 몇 초의 기록
  adb logcat -d -v time -s HiddenLink:V Vpn:V AdbDebuggingManager:V AdbService:V adbd:V ConnectivityService:I WifiService:I NsdService:V AdbWifiNetworkMonitor:V |
    grep -v -E 'requestNetwork|releasing NetworkRequest|listenForNetwork|Dropping|ethernet' | tail -"$1" | cut -c1-230
}
greedy() { # 기다리던 백업 노릇: 여덟 개가 쉬지 않고 받는다. 셸(2000)의 사용량으로 잡힌다
  adb shell 'nohup sh -c "for i in 1 2 3 4 5 6 7 8; do while :; do (printf \"GET /ubuntu/dists/noble/main/binary-amd64/Packages.gz HTTP/1.0\r\nHost: azure.archive.ubuntu.com\r\n\r\n\"; sleep 6) | nc -w 6 azure.archive.ubuntu.com 80; sleep 0.2; done & done; wait" >/dev/null 2>&1 &'
}
stop_greedy() { adb shell "pkill -f '[a]zure.archive'"; }
alone() { # <이름>: Wi-Fi가 없는 데서 앱을 열어 두고, 아이폰 핫스팟에 붙는 것
  adb shell am force-stop $PKG; adb shell svc wifi disable; wait_for 10 not on_wifi; adb shell svc data disable
  open_app; sleep 4; netstats; local shell all; shell=$(used 1 2000); all=$(used 1)
  greedy; sleep 1; adb shell svc wifi enable; sleep 2; echo "붙기 시작 $(now)"
  adb shell cmd wifi connect-network AndroidWifi open >/dev/null; wait_for 60 borrowed; local ok=$?
  echo "빌림 $(now)"; wait_for 10 not on_wifi; echo "떠남 $(now)"; stop_greedy; sleep 2; netstats
  echo "결과: $1: 권한 $([ $ok = 0 ] && echo 받음 || echo 못 받음), 다른 앱이 쓴 양 $(($(used 1 2000) - shell))바이트, Wi-Fi 전체 $all → $(used 1)"
  timeline 45
}

echo "$(adb shell getprop ro.build.fingerprint)"
adb shell settings put global hide_error_dialogs 1
adb install -r "$APK" >/dev/null || exit 1
adb shell svc wifi enable; wait_for 15 on_wifi || adb shell cmd wifi connect-network AndroidWifi open
check '탭이 Wi-Fi에 연결됨' wait_for 40 on_wifi
adb shell settings put global development_settings_enabled 1
check '막기 전에는 웹 요청이 됨' wait_for 10 fetch_directly 1.1.1.1 / 301
open_app; sleep 2; check '권한을 물음' ask; tap "$ALLOW" 6; sleep 1; tap "$ALLOW" 4; sleep 2
check '시스템이 VPN을 허락받음' tap "$OK" 8; sleep 2

step '첫 페어링: Wi-Fi 설정을 여는 데서 시작'
adb shell svc wifi disable; adb shell svc data disable; check 'Wi-Fi가 꺼짐' wait_for 10 not on_wifi
check 'Wi-Fi에 연결하라고 함' see '^태블릿을 Wi-Fi에 연결해 주세요$' 15; shot need-wifi
check 'Wi-Fi 설정 열기' tap '^Wi-Fi 설정 열기$' 10; sleep 3; shot wifi-settings
adb shell svc wifi enable; check '탭이 Wi-Fi에 연결됨' wait_for 40 on_wifi
check '다른 앱을 막음' wait_for 5 guard; shot joined
check '다른 앱의 웹 요청이 안 됨' not fetch_directly 1.1.1.1 / 301
adb shell dumpsys connectivity | grep -E 'NetworkAgentInfo' | cut -c1-420
open_app; check '화면은 처음부터 다 알려 줌' see '^이 태블릿에서 한 번 페어링해 주세요$' 10; shot back-in-app
check '무선 디버깅 열기' tap '^무선 디버깅 열기$' 20; check '설정이 무선 디버깅 자리에서 열림' find_wireless_debugging
tap "$WIRELESS" 10; sleep 2; echo "스위치를 누르기 전: $(is_guarded)"; shot wireless-off
tap '^(무선 디버깅 사용|Use wireless debugging)$' 5; sleep 2; shot allow
tap '(항상 허용|Always allow on this network)' 3; tap "$ALLOW" 6; sleep 2; shot wireless-on
echo "코드 창을 열기 전: $(is_guarded)"; check '무선 디버깅이 켜짐' not debugging_off
check '페어링 코드 창 열기' tap "$PAIR" 10; sleep 3; shot code
CODE=$($UI text . | grep -m1 -o -E '^[0-9]{6}$'); echo "페어링 코드 $CODE, $(is_guarded)"
adb shell cmd statusbar expand-notifications; sleep 2; shot notification
$UI expand '^페어링 코드를 입력하세요$'; sleep 1; check '알림의 코드 입력 버튼' tap '^코드 입력$' 0; sleep 1
type_text "${CODE:-0}"; echo "코드를 넣기 전: $(is_guarded)"; adb shell input keyevent 66
check '권한을 빌림' wait_for 25 borrowed; check '그 Wi-Fi에서 끊김' wait_for 10 not on_wifi
check '막은 것을 풂' wait_for 5 not guard; adb shell cmd statusbar collapse; sleep 1; shot borrowed; timeline 60

step '혼자 다시 받기: 막을 때와 막지 않을 때'
for round in 1 2 3; do
  adb shell appops set $PKG ACTIVATE_VPN allow; alone "막음 $round"
  adb shell appops set $PKG ACTIVATE_VPN deny; alone "막지 않음 $round"
done
adb shell appops set $PKG ACTIVATE_VPN allow

step '두 앱이 따로 페어링하면 먼저 한 페어링이 남는가'
adb shell am force-stop $PKG; unzip -p "$APK" lib/x86_64/libhlengine.so >/tmp/eng; adb push /tmp/eng /data/local/tmp/eng >/dev/null; adb shell chmod 755 /data/local/tmp/eng
check '탭이 Wi-Fi에 연결됨' rejoin
keys() { adb shell su 0 ls -l /data/misc/adb; adb shell su 0 cat /data/misc/adb/adb_keys | sed -E 's/^(.{24}).*(.{12} .*)$/\1…\2/'; adb shell su 0 cat /data/misc/adb/adb_temp_keys.xml | tr -c '[:print:]\n' '.' | grep -o -E '(hiddenlink|unknown|@[a-z]+|lastConnection|allowed|wifiAP|bssid)' | sort | uniq -c; }
keys
adb shell settings put global adb_wifi_enabled 1; sleep 2
adb shell am start -a android.settings.APPLICATION_DEVELOPMENT_SETTINGS --es ':settings:fragment_args_key' toggle_adb_wireless >/dev/null
find_wireless_debugging; tap "$WIRELESS" 10; sleep 2; shot second-wireless
$UI text . | head -30
check '둘째 앱의 코드 창' tap "$PAIR" 10; sleep 3; shot second-code; TEXT=$($UI text .); echo "$TEXT" | head -20
CODE=$(grep -m1 -o -E '^[0-9]{6}$' <<<"$TEXT"); PORT=$(grep -o -E '[0-9.]+:[0-9]{4,5}' <<<"$TEXT" | tail -1 | cut -d: -f2); echo "코드 $CODE 포트 $PORT"
adb shell "/data/local/tmp/eng adb-pair /data/local/tmp/key $PORT $CODE; echo 페어링 \$?"; sleep 3; shot second-paired; $UI text . | head -30; keys
adb shell input keyevent HOME; adb shell settings put global adb_wifi_enabled 0; sleep 2
open_app; if wait_for 60 borrowed; then echo '결과: 먼저 페어링한 앱이 그대로 권한을 빌림'; else echo '결과: 먼저 한 페어링이 지워짐'; fi
timeline 40
second() { # 둘째 앱이 지금 무선 디버깅에 붙을 수 있는가
  adb shell settings put global adb_wifi_enabled 1; sleep 3; local port
  port=$(adb shell getprop service.adb.tls.port | tr -d '\r'); echo "무선 디버깅 포트 $port"
  adb shell "/data/local/tmp/eng adb-shell /data/local/tmp/key $port 'echo 둘째 앱이 붙음'; echo 종료 \$?"
}
adb shell am force-stop $PKG; wait_for 5 on_wifi || rejoin; second
step '탭을 다시 켠 뒤'
adb shell settings put global adb_wifi_enabled 0; adb reboot; sleep 5; timeout 180 adb wait-for-device
check '부팅' wait_for 180 eval '[ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d "\r")" = 1 ]'; sleep 10
adb shell svc data disable; on_wifi || rejoin; if wait_for 90 borrowed; then echo '결과: 다시 켠 뒤에도 먼저 페어링한 앱이 권한을 빌림'; else echo '결과: 다시 켠 뒤 먼저 한 페어링이 지워짐'; fi
timeline 40; adb shell am force-stop $PKG; on_wifi || rejoin; second; keys
finish
