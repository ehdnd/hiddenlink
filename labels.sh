#!/usr/bin/env bash
# 실험: 시스템이 사용량을 셀 때 어느 인터페이스를 Wi-Fi로 여기는가. 사용법: labels.sh <apk>
set -uo pipefail
cd "$(dirname "$0")"; APK=$1 PKG=app.hiddenlink.tab UI="python3 ci/ui.py"; OUT=$(mktemp -d)
SDK=$(adb shell getprop ro.build.version.sdk | tr -d '\r')
root() { adb shell su 0 "$@"; }
say() { echo "$(date +%T) $*"; }
wait_for() { for _ in $(seq "$1"); do "${@:2}" && return; sleep 1; done; say "기다렸지만 안 됨: ${*:2}"; return 1; }
not() { ! "$@"; }
on_wifi() { adb shell cmd wifi status | grep 'connected to' >/dev/null; }
hotspots() { adb shell dumpsys wifi >"$OUT/wifi.txt"; sed -n '/^Dump of WifiActiveModeWarden/,/Dump of ActiveModeWarden.Graveyard/p' "$OUT/wifi.txt" | sed -n '/Dump of SoftApManager/,/^$/p'; }
hotspot() { hotspots | grep 'Dump of SoftApManager' >/dev/null; }
ap_name() { hotspots | sed -n 's/^ *mApInterfaceName: *//p' | head -1; }
vpn() { adb shell ip -o link | grep ' tun0:' >/dev/null; }
borrowed() { adb shell dumpsys activity processes | grep "ActiveInstrumentation.*$PKG" >/dev/null; }
labels() { # 지금 이름표가 붙은 인터페이스
  adb shell dumpsys netstats >"$OUT/ns.txt"
  echo "    이름표: $(sed -n '/Active interfaces/,/Active UID/p' "$OUT/ns.txt" | grep 'iface=' | sed -E 's/^ *iface=([^ ]+) ident=\[?\{?(.*)/\1 \2/; s/, (metered|defaultNetwork|oemManaged|subId|ratType|roaming)=[^,}]*//g' | cut -c1-120 | tr '\n' '|')"
}
used() { adb shell dumpsys netstats --poll >/dev/null; adb shell dumpsys netstats --full --uid >"$OUT/full.txt"; python3 ci/netstats.py 1 <"$OUT/full.txt"; }
base() { BASE=$(used); }
grew() { local now a b; now=$(used); a=($BASE) b=($now); say "$1: Wi-Fi 사용량 +$((b[1] - a[1]))바이트 (앱마다 센 합 +$((b[2] - a[2])))"; labels; BASE=$now; }
blast() { # 숨김 Wi-Fi로 약 700KB를 내보낸다
  local ap brd before; ap=$(ap_name); brd=$(adb shell ip -4 -o addr show dev "$ap" | grep -o -E 'brd [0-9.]+' | cut -d' ' -f2)
  before=$(root cat /sys/class/net/$ap/statistics/tx_bytes | tr -d '\r')
  root ping -b -I "$ap" -s 1400 -c 500 -i 0.01 "$brd" >/dev/null 2>&1
  say "    $ap 로 내보낸 양: $(($(root cat /sys/class/net/$ap/statistics/tx_bytes | tr -d '\r') - before))"
}
phone_on() { adb reverse tcp:7890 tcp:7890 >/dev/null; }
phone_off() { adb reverse --remove tcp:7890 >/dev/null 2>&1; }
start() { $UI tap '^연결 시작$' 15 >/dev/null; }
stop() { $UI tap '^연결 끊기$' 15 >/dev/null; wait_for 15 not hotspot; }
connected() { $UI find '^연결되었습니다$' 0 >/dev/null; }
logs() { adb logcat -d -v time -s HiddenLink:V | tail -"$1" | cut -c1-200; }

say "$(adb shell getprop ro.build.fingerprint)"; adb shell settings put global hide_error_dialogs 1
adb install -r "$APK" >/dev/null || exit 1
for p in NEARBY_WIFI_DEVICES POST_NOTIFICATIONS; do adb shell pm grant $PKG android.permission.$p; done; adb shell appops set $PKG ACTIVATE_VPN allow
python3 iphone/hiddenlink.py --port 7890 --code 123456 --egress none --listen 127.0.0.1 >/dev/null 2>&1 & trap 'kill $(jobs -p) 2>/dev/null' EXIT
open_app() { adb shell am start -W -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -f 0x10200000 -n $PKG/.MainActivity | grep Error; }
open_app; sleep 3; adb shell am force-stop $PKG
P=/data/data/$PKG/shared_prefs/settings.xml
root "sh -c 'sed -e \"s#<string name=.phone_address.></string>#<string name=\\\"phone_address\\\">127.0.0.1</string>#; s#<string name=.code.></string>#<string name=\\\"code\\\">123456</string>#\" $P >/data/local/tmp/s.xml; cat /data/local/tmp/s.xml >$P'"; root cat $P | grep -E 'phone_address|code'
[ "$SDK" -lt 36 ] || { adb shell am instrument -w $PKG/.SystemPermission >/dev/null 2>&1 & wait_for 25 borrowed; sleep 3; }
open_app; sleep 2
adb shell dumpsys wifi | grep -i -E 'concurren' | head -5

say '== A. 일반 Wi-Fi가 끊긴 뒤에 켜기. 탭에 다른 인터넷은 없음'
adb shell svc wifi enable; wait_for 15 on_wifi || adb shell cmd wifi connect-network AndroidWifi open; wait_for 40 on_wifi; adb shell svc data disable; sleep 3
say '일반 Wi-Fi에 붙어 있음'; labels
adb shell svc wifi disable; wait_for 15 not on_wifi; sleep 3
base; say '일반 Wi-Fi를 끊은 뒤'; labels
phone_off; start; wait_for 25 hotspot; sleep 2; say "숨김 Wi-Fi가 $(ap_name)에 켜짐"
grew '켜진 직후'
blast; grew '아이폰을 기다리는 동안 700KB'
phone_on; wait_for 30 connected; sleep 2; grew '연결된 뒤'
blast; grew '연결된 채로 700KB'
stop; phone_off

say '== B. 일반 Wi-Fi에 붙은 채로 켜기'
adb shell svc wifi enable; wait_for 40 on_wifi; sleep 4; labels; base
start; wait_for 25 hotspot; sleep 2; grew '켜진 직후'
blast; grew '아이폰을 기다리는 동안 700KB'
phone_on; wait_for 30 connected; sleep 2; grew '연결된 뒤'
blast; grew '연결된 채로 700KB'

say '== C. 연결된 채로 숨김 Wi-Fi가 죽고, 그 사이 일반 Wi-Fi가 돌아왔다가 다시 켜짐'
adb shell ps -A | grep -i -E 'hostapd|wpa_supplicant'
back=0
for round in 1 2 3 4 5; do
  pid=$(root pidof hostapd | tr -d '\r'); root kill -9 $pid; say "hostapd($pid)를 죽임 $round"; sleep 1
  for _ in $(seq 25); do on_wifi && { back=1; say '  일반 Wi-Fi가 돌아옴'; labels; }; hotspot && break; sleep 0.3; done
  sleep 2; say "  숨김 Wi-Fi: $(ap_name)"; labels; [ $back = 1 ] && break
done
base; blast; grew '다시 켜진 뒤 700KB'
wait_for 10 connected; vpn && say 'VPN 열려 있음'
stop
say '== 앱의 기록'; logs 60
