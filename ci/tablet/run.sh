#!/usr/bin/env bash
# 켜져 있는 에뮬레이터에서 탭 앱을 화면대로 눌러 가며 시험한다. 아이폰 자리는 이 컴퓨터에서 도는 hiddenlink.py가 맡는다.
# 사용법: run.sh <apk> <화면 저장 폴더> <시험에만 쓰는 다른 VPN 앱의 apk>
set -uo pipefail
APK=$1 SHOTS=$2 OTHER_VPN_APK=$3; mkdir -p "$SHOTS"; cd "$(dirname "$0")" || exit 1
PKG=app.hiddenlink.tab; OTHER_VPN=app.hiddenlink.othervpn; UI="python3 ../ui.py"; PHONE_LOG="$SHOTS/phone.log"
SDK=$(adb shell getprop ro.build.version.sdk | tr -d '\r')
# 정식 빌드의 에뮬레이터는 언어를 바꿀 수 없어 시스템 화면이 영어로 나온다.
ALLOW='^(허용|Allow)$' OK='^(확인|OK)$'
WIRELESS='^(무선 디버깅|Wireless debugging)$' PAIR='^(페어링 코드로 기기 페어링|Pair device with pairing code)$'
FAILED=0; N=0

step() { echo "--- $*"; }
shot() { # 화면을 파일로 남기고 로그에도 찍는다
  N=$((N + 1)); local file; file="$(printf %02d $N)-$1.png"
  adb exec-out screencap -p >"$SHOTS/$file"; echo "@@SHOT $file"; base64 -w 1000 "$SHOTS/$file"; echo '@@END'
}
check() {
  if "${@:2}"; then echo "통과: $1"; else echo "실패: $1"; FAILED=1; shot failed; $UI text . | head -40
    adb logcat -d -v time -s HiddenLink:V AndroidRuntime:E | tail -20; adb shell cmd wifi status | head -8; adb shell ip -4 -o addr | cut -c1-120; fi
}
tap() { $UI tap "$@"; }
see() { $UI find "$@" >/dev/null; }
wait_for() { for _ in $(seq "$1"); do "${@:2}" && return; sleep 1; done; return 1; }
not() { ! "$@"; }
open_app() { # 시작 아이콘을 누른 것
  adb shell am start -W -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -f 0x10200000 -n $PKG/.MainActivity | grep -E 'LaunchState|Error'
}
in_front() { adb shell dumpsys window | grep "mCurrentFocus=.* $PKG/" >/dev/null; }
leave_and_return() { # 홈 화면으로 나갔다가 앱을 다시 연다. 느린 컴퓨터에서는 홈 화면이 늦게 떠서 앱을 덮을 수 있다
  adb shell input keyevent HOME; wait_for 20 not in_front; sleep 3; open_app; wait_for 20 in_front
}
saved_wifi() { adb shell cmd wifi list-networks | grep AndroidWifi >/dev/null; }
on_wifi() { # Android 10에는 cmd wifi status가 없다
  if [ "$SDK" -lt 30 ]; then adb shell dumpsys connectivity | grep 'NetworkAgentInfo.*WIFI.*state: CONNECTED' >/dev/null
  else adb shell cmd wifi status | grep 'connected to' >/dev/null; fi
}
pairing_kept() { [ "$(adb shell settings get global adb_allowed_connection_time | tr -d '\r')" = 0 ]; }
last_log() { adb logcat -d -v time -s "$1" | grep -E "$2" | tail -1; } # <앱> <글자>: 앱이 그렇게 적은 마지막 기록
borrowed() { # 살아 있는 앱에 셸이 붙어 있고, 마지막으로 붙었을 때 권한을 빌렸는가
  adb shell dumpsys activity processes | grep "mInstr=.*$PKG" >/dev/null && last_log HiddenLink '셸' | grep '셸에 VPN을 허용함' >/dev/null
}
has_new_log() { local last; last=$(last_log "$1" "$2"); [ "$last" ] && [ "$last" != "$3" ]; }
run_until_log() { # <초> <앱> <글자> <명령…>: 명령을 실행하고, 앱이 그렇게 새로 적을 때까지 기다린다
  local before; before=$(last_log "$2" "$3"); "${@:4}"; wait_for "$1" has_new_log "$2" "$3" "$before"
}
attach() { # <초> <명령…>: 앱이 셸에 붙으려 할 때까지 기다린다. 화면을 읽는 uiautomator도 셸에 붙는데, 둘이 겹치면 앱이 붙지 못한다
  run_until_log "$1" HiddenLink '셸에 VPN을 허용함|셸의 권한을 다른 앱이 빌리고 있음' "${@:2}"
}
COMMAND="adb shell am instrument -w $PKG/.SystemPermission"
run_on_pc() { $COMMAND >/dev/null 2>&1 & PC=$!; } # PC에서 권한을 받는 명령
turn_on_screen_reader() { adb shell settings put secure enabled_accessibility_services $OTHER_VPN/.ScreenReader; } # TalkBack 노릇
screen_reader_on() { adb shell dumpsys accessibility | grep 'Bound services:{Service' >/dev/null; }
hotspots() { # 지금 켜져 있는 AP의 기록. 이미 꺼진 AP의 기록은 Graveyard 아래에 있다
  adb shell dumpsys wifi >"$SHOTS/wifi.txt"
  sed -n '/^Dump of WifiActiveModeWarden/,/Dump of ActiveModeWarden.Graveyard/p' "$SHOTS/wifi.txt" | sed -n '/Dump of SoftApManager/,/^$/p'
}
hotspot() { hotspots | grep 'Dump of SoftApManager' >/dev/null; }
hidden() { local found; found=$(hotspots | grep -i -o -E 'hiddenSsid[ =:]+(true|false)' | sort -u); echo "$found"; [[ $found == *true && $found != *false* ]]; }
vpn() { adb shell ip -o link | grep -E ' tun[0-9]+:' >/dev/null; }
other_vpn() { adb shell ip -4 -o addr show up | grep ' 10\.99\.0\.1' >/dev/null; } # 빼앗긴 VPN의 인터페이스는 꺼진 채로 남는다
turn_on_other_vpn() { # [값…]
  adb shell am start -n $OTHER_VPN/.Screen --ez on true "$@" | grep Error; wait_for 10 other_vpn
}
allow_other_vpn() { # 시스템의 물음에 사용자가 할 허락. Android 15는 갓 설치한 앱에 준 허락을 가끔 잃으므로 남아 있는지 본다
  adb shell appops set $OTHER_VPN ACTIVATE_VPN allow; adb shell appops get $OTHER_VPN ACTIVATE_VPN | grep ': allow' >/dev/null
}
take_vpn_slot() { # 다른 VPN 앱이 자리만 가져가고 VPN은 켜지 않는다. 켰다가 끈 것과 같다
  run_until_log 10 OtherVpn '자리를 가져옴' adb shell am start -n $OTHER_VPN/.Screen
}
run_borrower() { adb shell am instrument -w "$@" $OTHER_VPN/.Borrower | grep Error & }
take_permission() { # [값…]: 다른 VPN 앱이 셸의 권한을 빌린다. 강제 종료할 때까지 쥐고 있다
  run_until_log 20 OtherVpn '권한을 빌림' run_borrower "$@"
}
TAKEN='^다른 앱이 숨김 Wi-Fi 권한을 쓰고 있습니다$'
noticed() { adb shell dumpsys notification --noredact | grep "android.title=.*($1)" >/dev/null; } # <제목>: 그런 알림이 떠 있는가
take_empty_vpn() { # 숨김 Wi-Fi를 켜는 동안에만 여는 빈 VPN을 빼앗는다. 빼앗았으면 그 인터페이스가 앱이 닫을 때까지 꺼진 채로 남는다
  adb shell "up() { ip -4 -o addr show up | grep ' 192\.0\.2\.1' >/dev/null; }
    for _ in \$(seq 1000); do up && break; sleep 0.01; done; am start -n $OTHER_VPN/.Screen >/dev/null
    for _ in \$(seq 1000); do up || break; sleep 0.01; done; ip -4 -o addr | grep ' 192\.0\.2\.1' >/dev/null"
}
start_and_lose_empty_vpn() { # 빼앗기 전에 숨김 Wi-Fi가 켜져 앱이 스스로 닫았으면 끊고 다시 한다
  for _ in 1 2 3 4 5; do
    take_empty_vpn & start_without_phone; wait $! && return
    echo '빈 VPN이 먼저 닫혀 다시 시작'; tap '^연결 끊기$' 10; see '^꺼져 있습니다$' 15
  done; return 1
}
start_without_phone() { adb reverse --remove tcp:7890; tap '^연결 시작$' 10; } # 아이폰이 아직 오지 않은 것
waiting() { see '^아이폰에서 히든링크를 켜 주세요$' "$1"; } # 아이폰 자리에서 아무것도 듣지 않으므로 앱이 꺼진 것으로 보인다
save_wifi_mode() { # 저장된 연결 방식을 바꿔 적는다. 파일을 새로 만들면 앱이 읽을 수 없으므로 내용만 바꾼다
  local file=/data/data/$PKG/shared_prefs/settings.xml
  adb shell "su 0 sh -c 'x=\$(sed \"s/BUILT_IN/$1/\" $file); echo \"\$x\" >$file; grep $1 $file'"
}
no_other_internet() { adb shell dumpsys connectivity | grep 'Active default network: none' >/dev/null; }
debugging_off() { [ "$(adb shell settings get global adb_wifi_enabled | tr -d '\r')" != 1 ]; }
debugging_set_by() { # 무선 디버깅을 마지막으로 켜거나 끈 앱. 시스템은 설정마다 누가 바꿨는지 적어 둔다
  adb shell dumpsys settings | sed -n 's/.* name:adb_wifi_enabled pkg:\([^ ]*\) .*/\1/p' | head -1
}
ask() { # 앱이 권한을 묻게 한다. 시스템의 권한 앱이 마침 그때 갱신되면 묻는 창도 함께 꺼지는데, 그때는 다시 누른다
  tap '^연결 시작$' 10; sleep 2; see "$ALLOW" 6 && return
  adb logcat -b events -d | grep 'wm_finish_activity.*GrantPermissionsActivity,proc died' && tap '^연결 시작$' 10 && see "$ALLOW" 10
}
type_text() { # 한 글자씩 넣고 확인한다. 에뮬레이터가 글자를 빠뜨리거나 한글 키보드가 순서를 바꿀 때가 있다
  local i
  for _ in 1 2 3; do
    for ((i = 0; i < ${#1}; i++)); do adb shell input text "${1:i:1}"; done; sleep 1
    see "^${1//./\\.}$" 0 && return
    echo "입력이 $1과 달라 다시 입력"
    adb shell input keyevent KEYCODE_MOVE_END; adb shell input keyevent $(printf 'KEYCODE_DEL %.0s' {1..20})
  done
}
http() { # <호스트> <경로>. 안드로이드에 curl이 없는 판이 있어 nc로 한다
  adb shell "(printf 'GET $2 HTTP/1.0\r\nHost: $1\r\n\r\n'; sleep ${3:-3}) | nc -w 20 $1 80"
}
fetch_directly() { http "$1" "$2" | head -1 | grep " $3 "; }
fetch() { vpn && fetch_directly "$@"; } # VPN이 없어도 탭의 일반 Wi-Fi로는 되므로 VPN부터 본다
download() { # 1.8 MB를 받는다. archive.ubuntu.com의 주소 열두 개 가운데 답하지 않는 것이 있을 때가 있다. azure는 러너와 같은 곳에 있는 사본이다
  local host size
  for host in azure.archive.ubuntu.com archive.ubuntu.com azure.archive.ubuntu.com; do
    size=$(http $host /ubuntu/dists/noble/main/binary-amd64/Packages.gz 8 | wc -c); echo "내려받기: $size바이트 ($host)"
    [ "$size" -gt 1000000 ] && return
  done
}
netstats() { # 데이터 사용량을 파일에 적어 둔다
  adb shell dumpsys netstats --poll >/dev/null; adb shell dumpsys netstats --full --uid >"$SHOTS/netstats.txt"
}
used() { python3 netstats.py "$@" <"$SHOTS/netstats.txt"; } # <종류> [uid]
transports() { # VPN에 붙은 네트워크 표시
  adb shell dumpsys connectivity | grep -o 'NetworkAgentInfo{.*' | grep -o -m1 'Transports: [A-Z_|]*VPN[A-Z_|]*'
}
warned() { adb shell dumpsys notification --noredact | grep "NotificationRecord.*pkg=$PKG" | grep 'id=4 ' >/dev/null; }
LEFT_ON='^태블릿의 일반 Wi-Fi가 켜져 있습니다$'
ap_name() { hotspots | sed -n 's/^ *mApInterfaceName: *//p' | head -1; }
ap_broadcast() { adb shell ip -4 -o addr show dev "$(ap_name)" | sed -n 's/.* brd \([0-9.]*\) .*/\1/p' | head -1; }
ap_ready() { [ "$(ap_broadcast)" ]; }
add_interface() { # Android 10의 커널에는 dummy가 없다
  adb shell 'su 0 ip link add hs0 type dummy 2>/dev/null || { su 0 ip link add hs0 type veth peer name hs1; su 0 ip link set hs1 up; }
    su 0 ip addr add 192.168.77.1/24 dev hs0; su 0 ip link set hs0 up'
}
turn_on_hotspot() { # 사용자가 시스템 설정에서 켜는 핫스팟. 에뮬레이터의 시스템이 한 번에 켜지 못할 때가 있다
  for _ in 1 2; do
    adb shell su 0 cmd wifi start-softap other wpa2 12345678; wait_for 20 hotspot && return
    adb logcat -d -v time | grep -E 'SoftAp|ActiveModeWarden|hostapd' | tail -30; adb shell su 0 cmd wifi stop-softap
  done
  return 1
}
sent() { adb shell su 0 cat "/sys/class/net/$1/statistics/tx_bytes" | tr -d '\r'; }
wide_buffers() { # 시스템이 받는 버퍼를 작게 주면 엔진이 아이폰으로 가는 연결에 더 크게 잡는가
  local kernel limit mine
  adb shell 'sleep 8 | nc 1.1.1.1 80' >/dev/null & sleep 2 # 열려 있는 연결 하나
  kernel=$(adb shell uname -r | tr -d '\r'); limit=$(adb shell su 0 cat /proc/sys/net/ipv4/tcp_rmem | tr -d '\r' | awk '{ print $3 }')
  mine=$(adb shell su 0 ss -tmn dport = :7890 | grep -o 'rb[0-9]*' | tr -d rb | sort -n | tail -1)
  echo "커널 $kernel, 시스템은 $limit바이트까지, 엔진의 연결은 ${mine:-모름}"
  [ "$limit" -ge 131072 ] || [ "$(printf '5.15\n%s\n' "$kernel" | sort -V | head -1)" != 5.15 ] || [ "${mine:-0}" -ge 262144 ]
}
send_over_ap() { # 탭이 만든 Wi-Fi의 인터페이스로 700KB를 직접 내보낸다. 시험의 다른 통신은 디버깅 연결로 오간다
  wait_for 20 ap_ready || { echo '탭이 만든 Wi-Fi에 주소가 없음'; return 1; }
  local ap before; ap=$(ap_name); before=$(sent "$ap")
  adb shell su 0 ping -b -I "$ap" -s 1400 -c 500 -i 0.01 "$(ap_broadcast)" >/dev/null
  echo "$ap로 나간 양: $before → $(sent "$ap")"; [ "$(sent "$ap")" -gt $((before + 500000)) ]
}
not_recorded() { # WIFI_USED를 적어 둔 뒤로 Wi-Fi 사용량이 늘지 않았는가
  netstats; echo "기록된 Wi-Fi 사용량: $WIFI_USED → $(used 1)"; [ "$(used 1)" = "$WIFI_USED" ]
}
broke() { # 앱이 죽었거나 응답하지 않은 기록. 탭을 다시 켜거나 앱을 지워도 남는다
  { for kind in crash native_crash anr; do adb shell dumpsys dropbox --print data_app_$kind; done; adb logcat -b crash -d; } |
    grep -A 25 "Process: $PKG"
}
reached_phone() { grep -q "$1" "$PHONE_LOG"; }
keyboard() { adb shell dumpsys input_method | grep 'mInputShown=true' >/dev/null; }
finish() {
  step '앱의 기록'
  check '앱이 죽거나 응답하지 않은 적이 없음' not broke
  adb logcat -d -v time -s HiddenLink:V AndroidRuntime:E | tail -60 | cut -c1-240
  adb logcat -b crash -d | tail -30
  tail -n 30 "$PHONE_LOG" | tr '\r' '\n' | tail -30
  exit $FAILED
}

at_wireless_debugging() { # 시험이 화면을 넘기지 않아도 보이는가
  local screen; screen=$($UI text .)
  grep -q -E '^(개발자 옵션 사용|Use developer options)$' <<<"$screen" && grep -q -E "$WIRELESS" <<<"$screen"
}
find_wireless_debugging() { # 설정 앱이 그 줄까지 저절로 내려간다. 가끔 지나쳐서 멈추므로, 그때는 안내대로 위쪽에서 찾는다
  wait_for 15 at_wireless_debugging && return
  echo '설정이 무선 디버깅을 지나쳐 멈춤'
  for _ in $(seq 25); do adb shell input swipe 640 300 640 600 300; sleep 1; at_wireless_debugging && return; done
  return 1
}

get_permission() {
  step '숨김 Wi-Fi 권한: 개발자 옵션'
  check '개발자 옵션을 켜라고 안내함' see '^개발자 옵션을 켜 주세요$' 10; shot permission-developer
  adb shell settings put global development_settings_enabled 1 # 빌드번호를 일곱 번 누른 것
  check '나갔다가 다시 엶' leave_and_return; sleep 2; check '앱이 그대로 앞에 있음' in_front; shot permission-pairing
  check '무선 디버깅 안내' tap '^무선 디버깅 열기$' 20
  check '설정이 무선 디버깅 자리에서 열림' find_wireless_debugging; sleep 1; shot developer-options
  step '숨김 Wi-Fi 권한: 무선 디버깅'
  tap "$WIRELESS" 10; sleep 2; shot wireless-off
  tap '^(무선 디버깅 사용|Use wireless debugging)$' 5; sleep 2; shot allow
  tap '(항상 허용|Always allow on this network)' 3; tap "$ALLOW" 6; sleep 2; shot wireless-on
  check '페어링 코드 창 열기' tap "$PAIR" 10; sleep 3; shot code
  local code; code=$($UI text . | grep -m1 -o -E '^[0-9]{6}$'); echo "페어링 코드 $code"
  step '숨김 Wi-Fi 권한: 알림에 코드 입력'
  adb shell cmd statusbar expand-notifications; sleep 2; shot notification
  $UI expand '^페어링 코드를 입력하세요$'; sleep 1
  check '알림의 코드 입력 버튼' tap '^코드 입력$' 0; sleep 1
  type_text 000000; adb shell input keyevent 66
  check '틀린 코드라고 알림' wait_for 10 see '^코드가 맞지 않습니다$' 0; shot wrong-code
  $UI expand '^코드가 맞지 않습니다$'; sleep 1
  check '코드를 다시 입력할 수 있음' tap '^코드 입력$' 0; sleep 1
  type_text "${code:-0}"; shot typed; adb shell input keyevent 66
  check '권한을 빌림' wait_for 25 borrowed
  # 앱은 권한을 빌리면 바로 숨김 Wi-Fi를 켠다. 그래서 일반 Wi-Fi가 꺼지면 시스템도 무선 디버깅을 끈다(16)
  check '무선 디버깅은 사용자가 켠 그대로 둠' eval '! debugging_off || [ "$(debugging_set_by)" = android ]'
  check '페어링이 7일 뒤에 지워지지 않게 함' wait_for 10 pairing_kept
  adb shell cmd statusbar collapse; sleep 1; shot borrowed
}

echo "$(adb shell getprop ro.build.fingerprint) debuggable=$(adb shell getprop ro.debuggable) $(adb shell getprop persist.sys.locale)"
# 느린 컴퓨터에서는 홈 화면이 응답하지 않는다는 창이 떠서 앱을 덮는다. 창 없이 바로 끝내게 한다. 이 앱의 오류는 맨 끝에서 기록으로 확인한다.
adb shell settings put global hide_error_dialogs 1
adb install -r "$APK" >/dev/null || exit 1
ROOT=; adb shell su 0 true 2>/dev/null && ROOT=1 # 정식 빌드의 에뮬레이터에는 su가 없다
adb shell svc wifi enable
wait_for 15 on_wifi || adb shell cmd wifi connect-network AndroidWifi open # 저절로 붙지 않는 판(15)이 있다
check '탭이 Wi-Fi에 연결됨' wait_for 40 on_wifi
# ---- 실험 2: 켠 뒤로 네트워크에 한 번도 붙지 않았을 때 시스템이 정하는 TCP 버퍼 ----
rmem() { echo "버퍼 [$1] $(adb shell su 0 cat /proc/sys/net/ipv4/tcp_rmem | tr -d '\r' | tr '\t' ' ') | $(adb shell dumpsys connectivity | grep -m1 'Active default network' | tr -d '\r')"; }
fresh() { # 앱과 같은 권한 없는 사용자가 연 새 소켓의 버퍼. toybox nc가 연 연결을 본다
  adb shell 'sleep 6 | nc 127.0.0.1 7890' >/dev/null & sleep 2
  echo "새 연결의 버퍼: $(adb shell su 0 ss -tmn dport = :7890 | grep -o 'rb[0-9]*' | sort | uniq -c | tr '\n' ' ')"
}
if [ "$ROOT" ]; then
  echo "커널 $(adb shell uname -r | tr -d '\r'), 메모리 $(adb shell head -1 /proc/meminfo | tr -s ' ' | tr -d '\r')"
  rmem '처음'; adb shell svc data disable; adb shell svc wifi disable; wait_for 20 no_other_internet; sleep 3; rmem '모두 끔'
  adb reboot; sleep 5; timeout 180 adb wait-for-device
  wait_for 180 eval '[ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d "\r")" = 1 ]'; sleep 15
  adb logcat -G 16M; rmem '모두 끈 채로 다시 켬'; adb shell ip -4 -o addr | cut -c1-80
  adb reverse tcp:7890 tcp:7890 >/dev/null; python3 -m http.server 7890 >/dev/null 2>&1 & sleep 1; fresh; kill $!; wait $! 2>/dev/null
  adb logcat -d -v time -s ConnectivityService:V netd:V Netd:V | grep -iE 'tcp|new default network|RWmem' | cut -c1-230 | tail -8
  adb shell su 0 grep -rn 'tcp_rmem\|tcp.buffersize' /system/etc/init /vendor/etc/init /init.rc /system/etc/init.rc 2>/dev/null | cut -c1-200 | head
  adb shell svc wifi enable; wait_for 40 on_wifi; sleep 3; rmem 'Wi-Fi를 켬'
fi
exit 0
# ---- 여기까지 ----
python3 ../../iphone/hiddenlink.py --port 7890 --code 123456 --egress none --listen 127.0.0.1 --verbose >"$PHONE_LOG" 2>&1 &
trap 'kill $(jobs -p) 2>/dev/null' EXIT
# 탭의 127.0.0.1:7890이 곧 아이폰 자리다. 탭의 인터넷을 끊어도 이어져 있지만, 무선 디버깅을 켜고 끈 뒤에는 사라진 때가 있어 다시 잇는다
link_phone() { adb reverse tcp:7890 tcp:7890 >/dev/null; }
link_phone

step '아이폰 주소를 이 컴퓨터로 정하기'
open_app; sleep 2; shot start
tap '^설정$' 10; tap '^비워 두면 저절로 찾습니다$' 15
type_text 127.0.0.1; shot settings
check '주소가 그대로 들어감' see '^127\.0\.0\.1$' 3; check '키보드가 열려 있음' keyboard
tap '^저장$' 10; sleep 1; check '저장하면 키보드가 닫힘' wait_for 5 not keyboard

if [ "$SDK" -lt 33 ]; then # 앱이 Wi-Fi를 만들 수 없어 다른 핫스팟으로만 쓰는 판
  step '다른 핫스팟으로 연결'
  tap '^연결 시작$' 10; sleep 2; check '시스템이 VPN을 허락받음' tap "$OK" 8
  check '핫스팟을 켜라고 함' see '^숨김 핫스팟을 켜 주세요$' 15; shot hotspot-off
  add_interface # 핫스팟 자리
  check '코드를 물음' see '^아이폰의 연결 코드$' 25; type_text 123456; tap "$OK" 8
  check '연결됨' see '^연결되었습니다$' 25; shot connected
  check '일반 Wi-Fi에도 붙어 있다고 경고함' see '^태블릿이 일반 Wi-Fi에도 연결되어 있습니다$' 5
  check '웹 요청' fetch 1.1.1.1 / 301; check '웹 요청이 아이폰 자리를 지남' reached_phone '1\.1\.1\.1:80'
  check '이름으로 된 웹 요청' fetch connectivitycheck.gstatic.com /generate_204 204
  adb shell su 0 ip link del hs0; check '핫스팟이 꺼지면 다시 켜라고 함' see '^숨김 핫스팟을 켜 주세요$' 15
  add_interface; check '다시 켜면 이어짐' see '^연결되었습니다$' 40; check '웹 요청' fetch 1.1.1.1 / 301
  tap '^연결 끊기$' 10; check '꺼졌다고 나옴' see '^꺼져 있습니다$' 15; check 'VPN이 닫힘' wait_for 10 not vpn
  finish
fi

if [ "$ROOT" ]; then
  step '이 판에 없는 연결 방식이 저장되어 있을 때'
  adb shell am force-stop $PKG; check '없는 방식을 적어 넣음' save_wifi_mode AIRDROP
  open_app; check '앱이 꺼지지 않고 열림' see '^꺼져 있습니다$' 15; shot unknown-mode

  step '권한을 묻는 창이 저절로 꺼졌을 때'
  check '권한을 물음' ask; adb shell 'su 0 kill -9 $(pidof com.google.android.permissioncontroller)'
  check '첫 화면으로 돌아옴' see '^연결 시작$' 10; check '거절한 것으로 보지 않음' not see '권한이 필요합니다' 0; shot no-answer
  adb logcat -b events -c # 아래에서 창이 또 사라지면 새 기록으로 가린다
fi

step '연결 시작'
check '권한을 물음' ask; shot runtime-permission
tap "$ALLOW" 6; sleep 1; tap "$ALLOW" 4; sleep 2
step 'VPN 허락'
shot vpn; check '시스템이 VPN을 허락받음' tap "$OK" 8; sleep 2
[ "$SDK" -lt 36 ] || get_permission; link_phone
check '숨김 Wi-Fi가 켜짐' wait_for 20 hotspot
check '시스템이 이름을 숨긴 것으로 기록함' hidden

step '연결 코드'
check '코드를 물음' see '^아이폰의 연결 코드$' 25; type_text 123456; shot link-code
tap "$OK" 8; check '연결됨' see '^연결되었습니다$' 25; shot connected
check '앱도 숨김을 확인함' see '켜짐, 이름 숨김 확인됨' 5

if [ "$ROOT" ]; then # 실험: 셀룰러는 꺼진 채이고, 숨김 Wi-Fi를 켜느라 일반 Wi-Fi도 끊겼다
  rmem '숨김 Wi-Fi와 VPN만'; adb shell 'sleep 8 | nc 1.1.1.1 80' >/dev/null & sleep 2
  echo "엔진의 연결: $(adb shell su 0 ss -tmn dport = :7890 | grep -o 'rb[0-9]*' | sort | uniq -c | tr '\n' ' ')"
  sleep 20; rmem '숨김 Wi-Fi와 VPN만: 20초 뒤'
  adb logcat -d -v time -s ConnectivityService:V | grep -iE 'tcp|new default network' | cut -c1-230 | tail -12
fi
finish
step '탭의 인터넷'
netstats; WIFI_USED=$(used 1); VPN_USED=$(used 17); echo "지금까지 기록된 양: Wi-Fi $WIFI_USED, VPN $VPN_USED"
check 'VPN이 열림' vpn
check '웹 요청' fetch 1.1.1.1 / 301
check '웹 요청이 아이폰 자리를 지남' reached_phone '1\.1\.1\.1:80'
check '이름으로 된 웹 요청' fetch connectivitycheck.gstatic.com /generate_204 204
download
TOTAL='켠 뒤로 오간 양 [0-9.]+ MB'; check '오간 양이 화면에 나옴' see "$TOTAL" 5; shot total
step '탭에 다른 인터넷이 하나도 없을 때'
adb shell svc data disable
check '남은 것은 VPN뿐' wait_for 15 no_other_internet
check '웹 요청' fetch 1.1.1.1 / 301
check '이름으로 된 웹 요청' fetch connectivitycheck.gstatic.com /generate_204 204
[ -z "$ROOT" ] || check '연결마다 한 번에 더 많이 받음' wide_buffers
check '화면을 떠났다가 와도 연결되어 있음' eval 'leave_and_return; see "^연결되었습니다$" 10'

step '아이폰의 히든링크를 껐다가 켰을 때'
adb reverse --remove tcp:7890; check '꺼졌다고 나옴' see '^아이폰의 히든링크가 꺼졌습니다$' 40; shot phone-app-closed
check '알림도 같은 말을 함' noticed '아이폰의 히든링크가 꺼졌습니다'
link_phone; check '다시 켜면 이어짐' see '^연결되었습니다$' 20; check '웹 요청' fetch 1.1.1.1 / 301

step '탭의 Wi-Fi 사용량'
netstats; echo "내려받은 뒤 기록된 양: Wi-Fi $(used 1), VPN $(used 17)"
check '쓴 만큼 사용량이 기록되기는 함' [ "$(used 17)" != "$VPN_USED" ]
check 'Wi-Fi 사용량은 그대로임' [ "$(used 1)" = "$WIFI_USED" ]
check '일반 Wi-Fi 경고가 나오지 않음' not warned

if [ "$ROOT" ]; then
  check '숨김 Wi-Fi로 실제로 내보냄' send_over_ap
  check '그래도 Wi-Fi 사용량은 그대로임' not_recorded

  step '엔진이 갑자기 죽었을 때'
  adb shell 'su 0 kill -9 $(pidof libhlengine.so)'
  check 'VPN은 열린 채로 있음' vpn
  check '웹 요청이 다시 됨' wait_for 10 fetch 1.1.1.1 / 301
  check '다시 연결되었다고 나옴' see '^연결되었습니다$' 10
fi

step '연결된 채로 숨김 Wi-Fi의 설정을 바꿨을 때'
# 느린 컴퓨터에서는 앱이 켜 달라고 할 때 옛 Wi-Fi가 이미 다 꺼져 있을 수 있고, 안드로이드가 기록 한 줄을 잃는 때도 드물게 있다
WAIT='다 꺼지기를 기다림' TOO_SOON='실패: 대역 1'; WAITS=0; EARLIER=$(last_log HiddenLink "$TOO_SOON")
for band in '2\.4 GHz' 자동 '2\.4 GHz' 자동; do
  tap '^설정$' 10; check "주파수를 바꿈: $band" tap "^$band\$" 10
  before=$(last_log HiddenLink "$WAIT"); check '저장함' tap '^저장$' 15
  wait_for 5 has_new_log HiddenLink "$WAIT" "$before" && WAITS=$((WAITS + 1))
  check '다시 연결됨' see '^연결되었습니다$' 40; check '여전히 숨김' hidden
done
echo "네 번 가운데 기다린 것 $WAITS번"; check '켜 둔 것이 다 꺼지기를 기다려 다시 켬' [ $WAITS -gt 0 ]
check '너무 일찍 켜 달라고 한 적이 없음' not has_new_log HiddenLink "$TOO_SOON" "$EARLIER"
check '오간 양은 이어서 셈' see "$TOTAL" 5

step '연결 끊기'
tap '^연결 끊기$' 10
check '꺼졌다고 나옴' see '^꺼져 있습니다$' 15
check '탭의 Wi-Fi가 켜져 있다고 알려 줌' see "$LEFT_ON" 3; check '화면에 나왔으므로 알림은 없음' not warned
[ -z "$ROOT" ] || { adb shell su 0 am startservice -a $PKG.STOP -n $PKG/.LinkService; sleep 2; check '끊기를 두 번 눌러도 안내가 남음' see "$LEFT_ON" 0; }
tap '^설정$' 10; see '^DNS 서버' 15; tap '^저장$' 5; check '설정을 저장해도 안내가 남음' see "$LEFT_ON" 3
check '숨김 Wi-Fi가 꺼짐' wait_for 10 not hotspot
check '탭이 다시 Wi-Fi에 연결됨' wait_for 40 on_wifi
check 'VPN이 닫힘' wait_for 10 not vpn; shot stopped
netstats; WIFI_USED=$(used 1); check 'VPN 없이 웹 요청' wait_for 10 fetch_directly 1.1.1.1 / 301; netstats
check '비교: 일반 Wi-Fi로 쓴 양은 기록됨' [ "$(used 1)" != "$WIFI_USED" ]

step '탭의 Wi-Fi를 끈 채로'
adb shell svc wifi disable; check 'Wi-Fi가 꺼짐' wait_for 10 not on_wifi
check '켜져 있다는 안내가 화면에서 바로 사라짐' eval 'see "^꺼져 있습니다$" 5 && not see "$LEFT_ON" 0'
netstats; WIFI_USED=$(used 1); adb reverse --remove tcp:7890 # 아이폰이 아직 오지 않은 것
tap '^연결 시작$' 10; check '숨김 Wi-Fi가 켜지고 아이폰을 기다림' waiting 30
[ -z "$ROOT" ] || check '숨김 Wi-Fi로 실제로 내보냄' send_over_ap
check '아이폰을 기다리는 동안에도 Wi-Fi 사용량은 그대로임' not_recorded
link_phone; check '연결됨' see '^연결되었습니다$' 40
check '숨김 Wi-Fi가 켜져 있음' hidden; check '웹 요청' fetch 1.1.1.1 / 301
check '연결된 뒤에도 Wi-Fi 사용량은 그대로임' not_recorded
tap '^연결 끊기$' 10; check '꺼졌다고 나옴' see '^꺼져 있습니다$' 15
check 'Wi-Fi가 꺼져 있으므로 아무 안내도 없음' not see "$LEFT_ON" 0
adb shell svc wifi enable; check '탭이 다시 Wi-Fi에 연결됨' wait_for 40 on_wifi

step '알림에서 연결 끊기'
tap '^연결 시작$' 10; check '연결됨' see '^연결되었습니다$' 40
adb shell input keyevent HOME; wait_for 20 not in_front; adb shell cmd statusbar expand-notifications; sleep 2
$UI expand '^연결되었습니다$'; sleep 1; check '알림의 끊기 버튼' tap '^연결 끊기$' 0
check '알림이 남음' wait_for 10 warned; check '연결이 끝났다고 알림' see '^연결이 끝났습니다$' 5; shot left-on
adb shell cmd statusbar collapse; adb shell am kill $PKG # 시스템이 메모리를 비우려고 종료한 것. 16부터는 권한을 빌린 동안 종료되지 않는다
[ "$SDK" -ge 36 ] || check '앱이 종료됨' wait_for 5 not adb shell pidof $PKG
open_app; check '앱을 열면 화면에 나옴' see "$LEFT_ON" 5; check '알림은 사라짐' not warned
adb shell input keyevent HOME; wait_for 20 not in_front; adb shell svc wifi disable; sleep 1; open_app
check 'Wi-Fi를 끄고 다시 열면 안내가 없음' eval 'see "^꺼져 있습니다$" 5 && not see "$LEFT_ON" 0'
adb shell svc wifi enable; check '탭이 다시 Wi-Fi에 연결됨' wait_for 40 on_wifi

step '다른 VPN 앱과 번갈아 쓰기'
adb install "$OTHER_VPN_APK" >/dev/null; check '다른 VPN 앱이 VPN을 허락받음' wait_for 10 allow_other_vpn; adb shell svc wifi disable
GAVE_WAY='^다른 VPN이 켜져 연결을 멈췄습니다$'
take_vpn_slot # 미리 한 번 열어 두면 다음부터 빨리 뜬다
check '숨김 Wi-Fi를 켜는 동안 다른 앱이 VPN 자리를 가져감' start_and_lose_empty_vpn; check '아이폰을 기다림' waiting 40
link_phone; check '자리를 되찾아 연결됨' see '^연결되었습니다$' 40
check '연결된 동안 다른 VPN이 켜짐' turn_on_other_vpn
check '까닭을 알리며 끝남' see '^VPN이 꺼져 연결을 끊었습니다$' 10; check '숨김 Wi-Fi가 꺼짐' wait_for 10 not hotspot
start_without_phone; check '다시 시작하면 아이폰을 기다림' waiting 40; check '다른 VPN은 꺼짐' not other_vpn
check '기다리는 동안 다른 앱이 VPN 자리를 가져감' take_vpn_slot; sleep 8; check '계속 기다림' waiting 0
check '기다리는 동안 다른 VPN이 켜짐' turn_on_other_vpn
check '빼앗지 않고 물러남' see "$GAVE_WAY" 20; check '다른 VPN은 켜져 있음' other_vpn; shot gave-way
check '숨김 Wi-Fi가 꺼짐' wait_for 10 not hotspot
start_without_phone; check '다시 시작하면 아이폰을 기다림' waiting 40; check '다른 VPN은 꺼짐' not other_vpn
check '이 앱의 통신은 가져가지 않는 다른 VPN이 켜짐' turn_on_other_vpn --es except $PKG
sleep 8; check '계속 기다림' waiting 0
link_phone; check '아이폰을 찾아도 빼앗지 않고 물러남' see "$GAVE_WAY" 20; check '다른 VPN은 켜져 있음' other_vpn
tap '^연결 시작$' 10; check '다시 시작하면 연결됨' see '^연결되었습니다$' 40; check '다른 VPN은 꺼짐' not other_vpn
tap '^연결 끊기$' 10; check '꺼졌다고 나옴' see '^꺼져 있습니다$' 15
adb uninstall $OTHER_VPN >/dev/null; adb shell svc wifi enable; check '탭이 다시 Wi-Fi에 연결됨' wait_for 40 on_wifi

if [ "$ROOT" ]; then
  step '다른 핫스팟을 쓰고, 탭이 일반 Wi-Fi에도 붙어 있을 때'
  add_interface # 핫스팟 자리
  tap '^설정$' 10; check '아까 아래까지 본 설정이 맨 위에서 열림' wait_for 10 see '^다른 핫스팟 사용$' 0
  check '다른 핫스팟을 고름' tap '^다른 핫스팟 사용$' 8; tap '^저장$' 15; sleep 1
  tap '^연결 시작$' 10; check '연결됨' see '^연결되었습니다$' 40
  check '탭은 여전히 일반 Wi-Fi에 붙어 있음' on_wifi
  check '화면이 경고함' see '^태블릿이 일반 Wi-Fi에도 연결되어 있습니다$' 5; shot other-wifi
  check '알림이 경고함' warned
  echo "VPN의 표시: $(transports)"; check 'VPN에 Wi-Fi 표시가 붙지 않음' [ "$(transports)" = 'Transports: VPN' ]
  netstats; WIFI_USED=$(used 1 2000); VPN_USED=$(used 17 2000) # 2000 = 요청을 보내는 셸
  check '웹 요청' fetch 1.1.1.1 / 301
  download
  netstats; echo "셸이 쓴 양: Wi-Fi $WIFI_USED → $(used 1 2000), VPN $VPN_USED → $(used 17 2000)"
  check '내려받은 양은 VPN 사용량에만 기록됨' [ "$(used 1 2000)" = "$WIFI_USED" -a "$(used 17 2000)" -gt "$VPN_USED" ]
  adb shell svc wifi disable
  check '일반 Wi-Fi를 끊으면 경고가 사라짐' wait_for 10 not warned; sleep 1
  check '화면의 경고도 사라짐' not see '^태블릿이 일반 Wi-Fi에도' 0
  check '연결은 이어짐' fetch 1.1.1.1 / 301

  step '다른 핫스팟이 일반 Wi-Fi가 쓰던 인터페이스에 켜졌을 때'
  adb shell su 0 ip link del hs0; adb shell svc wifi enable; check '탭이 다시 Wi-Fi에 연결됨' wait_for 40 on_wifi
  check '핫스팟이 켜짐' turn_on_hotspot
  wait_for 10 ap_ready || adb shell su 0 ip addr add 192.168.77.1/24 brd + dev "$(ap_name)"
  check '핫스팟을 알아봄' see '^연결되었습니다$' 10
  netstats; WIFI_USED=$(used 1); check '핫스팟으로 실제로 내보냄' send_over_ap
  check 'Wi-Fi 사용량은 그대로임' not_recorded
  tap '^연결 끊기$' 10; check '꺼졌다고 나옴' see '^꺼져 있습니다$' 15; adb shell su 0 cmd wifi stop-softap >/dev/null
  tap '^설정$' 10; check '이 앱이 만들기로 되돌림' tap '^이 앱이 만들기$' 8; tap '^저장$' 15; sleep 1
  check '탭이 다시 Wi-Fi에 연결됨' wait_for 40 on_wifi

  # 숨김 Wi-Fi가 죽어서 시스템이 Wi-Fi를 스스로 되살린 뒤에는, 연결을 끊어도 일반 Wi-Fi가 돌아오지 않는다(13~15). 그래서 맨 끝에 한다.
  step '숨김 Wi-Fi가 갑자기 죽고, 다시 켜기 전에 일반 Wi-Fi가 돌아왔을 때'
  tap '^연결 시작$' 10; check '연결됨' see '^연결되었습니다$' 40
  adb shell "su 0 kill -STOP \$(pidof $PKG); su 0 kill -9 \$(pidof hostapd)" # 앱을 잠깐 세워 둔다
  check '일반 Wi-Fi가 돌아옴' wait_for 40 on_wifi
  adb shell "su 0 kill -CONT \$(pidof $PKG)"; check '숨김 Wi-Fi가 다시 켜짐' wait_for 20 hotspot
  check '다시 연결됨' see '^연결되었습니다$' 40; check '여전히 숨김' hidden
  netstats; WIFI_USED=$(used 1); check '숨김 Wi-Fi로 실제로 내보냄' send_over_ap
  check '다시 켠 뒤에도 Wi-Fi 사용량은 그대로임' not_recorded
  step '숨김 Wi-Fi의 주소가 사라졌을 때'
  add_interface; sleep 3 # 시스템의 네트워크 목록에 없는 다른 인터페이스에 주소가 있어도 알아채야 한다
  adb shell su 0 ip -4 addr flush dev "$(ap_name)"
  # 앱이 5초 만에 다시 켜므로 화면을 읽는 사이에 지나가 버릴 수 있다. 알림에도 같은 말이 나온다
  check '연결되지 않았다고 알림' wait_for 10 noticed '숨김 Wi-Fi를 켜는 중입니다'
  check '다시 켜서 연결됨' see '^연결되었습니다$' 40; check '여전히 숨김' hidden
  tap '^연결 끊기$' 10; check '꺼졌다고 나옴' see '^꺼져 있습니다$' 15; adb shell su 0 ip link del hs0
fi

if [ "$SDK" -ge 36 ]; then
  step '탭을 다시 켬'
  adb shell settings put global adb_wifi_enabled 0; adb reboot; sleep 5
  timeout 180 adb wait-for-device || { echo '실패: 에뮬레이터가 다시 켜지지 않음'; exit 1; }
  check '부팅' wait_for 180 eval '[ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d "\r")" = 1 ]'
  check '권한을 혼자 다시 빌림' wait_for 150 borrowed; shot rebooted
  check '켰던 무선 디버깅을 도로 끔' wait_for 10 debugging_off
  link_phone; adb shell input keyevent 82; open_app; sleep 2
  tap '^연결 시작$' 10
  check '아무것도 묻지 않고 다시 연결됨' see '^연결되었습니다$' 40; shot reconnected
  check '여전히 숨김' hidden

  check '권한을 받은 Wi-Fi는 그대로 저장되어 있음' saved_wifi

  step '권한을 받는 도중에 앱이 강제로 끝났을 때'
  tap '^연결 끊기$' 10; check '꺼졌다고 나옴' see '^꺼져 있습니다$' 15
  adb shell am force-stop $PKG; check '탭이 다시 Wi-Fi에 연결됨' wait_for 40 on_wifi
  open_app; adb shell "for _ in \$(seq 200); do [ \$(settings get global adb_wifi_enabled) = 1 ] && break; done; am force-stop $PKG"
  check '앱이 켠 무선 디버깅이 켜진 채 남음' eval 'not borrowed && not debugging_off'
  open_app; check '앱을 다시 열면 권한을 혼자 빌림' wait_for 60 borrowed
  check '남아 있던 무선 디버깅까지 끔' wait_for 10 debugging_off; check '이 앱이 끔' [ "$(debugging_set_by)" = $PKG ]
  adb shell am force-stop $PKG; adb shell settings put global adb_wifi_enabled 1; sleep 3 # 사용자가 켠 것
  open_app; check '권한을 혼자 다시 빌림' wait_for 60 borrowed; sleep 3
  check '사용자가 켠 무선 디버깅은 그대로 둠' not debugging_off; adb shell settings put global adb_wifi_enabled 0
  link_phone; tap '^연결 시작$' 10; check '다시 연결됨' see '^연결되었습니다$' 40

  step '다른 앱이 숨김 Wi-Fi 권한을 먼저 빌렸을 때'
  adb install "$OTHER_VPN_APK" >/dev/null
  adb shell am force-stop $PKG; check '탭이 다시 Wi-Fi에 연결됨' wait_for 40 on_wifi
  check '다른 앱이 권한을 빌림' take_permission
  open_app; check '혼자 받으려다 까닭을 알림으로 알림' wait_for 60 noticed '다른 앱이 숨김 Wi-Fi 권한을 쓰고 있습니다'
  tap '^연결 시작$' 10; check '화면에도 까닭이 나옴' see "$TAKEN" 10; shot permission-taken
  adb shell am force-stop $OTHER_VPN; attach 60 tap '^다시 받기$' 10; check '그 앱을 끝내면 다시 받음' borrowed
  wait_for 10 debugging_off; link_phone; check '받은 권한으로 연결됨' see '^연결되었습니다$' 40; check '여전히 숨김' hidden
  # 시스템은 거절당한 앞의 명령을 잊지 않고, 앱이 새로 뜨면 다시 붙인다. 그 명령은 이미 끝나 있다
  adb shell am force-stop $PKG; check '권한이 사라짐' wait_for 5 not borrowed; check '탭이 다시 Wi-Fi에 연결됨' wait_for 40 on_wifi
  open_app; check '앱을 다시 열면 권한을 혼자 빌림' wait_for 60 borrowed; wait_for 10 debugging_off
  link_phone; tap '^연결 시작$' 10; check '받은 권한으로 연결됨' see '^연결되었습니다$' 40; check '여전히 숨김' hidden

  if [ "$ROOT" ]; then
    step '아이폰 핫스팟에 붙어서 권한 받기'
    tap '^연결 끊기$' 10; check '꺼졌다고 나옴' see '^꺼져 있습니다$' 15
    adb shell am force-stop $PKG; check '권한이 사라짐' wait_for 5 not borrowed
    check '탭이 다시 Wi-Fi에 연결됨' wait_for 40 on_wifi
    adb shell su 0 ip addr add 172.20.10.2/28 dev wlan0 # 아이폰 핫스팟이 탭에 주는 주소
    open_app; check '권한을 혼자 다시 빌림' wait_for 60 borrowed
    check '바로 그 Wi-Fi에서 끊김' wait_for 3 not on_wifi; shot left-iphone
    check '저장된 네트워크에서도 지워짐' not saved_wifi
    sleep 20; check '다시 붙지 않음' not on_wifi
    link_phone; tap '^연결 시작$' 10; check '받은 권한으로 연결됨' see '^연결되었습니다$' 40; check '여전히 숨김' hidden
    adb shell cmd wifi list-networks
  fi

  step '전에 페어링한 탭에서 PC로 권한 받기'
  adb shell svc wifi disable; adb shell am force-stop $PKG; check '권한이 사라짐' wait_for 5 not borrowed
  turn_on_screen_reader; check '접근성 서비스가 켜짐' wait_for 15 screen_reader_on
  # 1.4까지의 앱처럼 빌렸다가 케이블을 뽑으면 접근성 서비스가 멈추고, 그 앱을 끝내고 다시 켜도 멈춰 있다
  check '다른 앱이 권한을 빌림' take_permission
  adb shell "pkill -f '[B]orrower'"; adb shell am force-stop $OTHER_VPN; turn_on_screen_reader; sleep 5
  screen_reader_on && echo '접근성 서비스가 멈추지 않았음. 이 Android에서는 다음 확인이 쉬워짐'
  attach 25 run_on_pc; check '권한을 빌림' borrowed; check '접근성 서비스가 움직임' wait_for 10 screen_reader_on
  adb shell settings delete secure enabled_accessibility_services >/dev/null; check '앱이 다시 열림' see '^연결 시작$' 15
  sleep 3; check '권한이 필요하다는 알림이 남지 않음' eval '! adb shell dumpsys notification --noredact | grep "NotificationRecord.*pkg=$PKG" | grep "id=[23] "'
  link_phone; tap '^연결 시작$' 10; check '연결됨' see '^연결되었습니다$' 40; check '여전히 숨김' hidden

  step '다른 앱이 먼저 빌린 권한을 PC로 받으려 할 때'
  adb shell am force-stop $PKG; check '다른 앱이 권한을 빌림' take_permission
  attach 25 run_on_pc; check '앱이 열려 까닭을 알림' see "$TAKEN" 15; sleep 5; check '까닭이 그대로 남아 있음' see "$TAKEN" 0
  adb shell am force-stop $OTHER_VPN; attach 25 run_on_pc; check '그 앱을 끝내고 다시 실행하면 첫 화면이 열림' see '^연결 시작$' 15
  link_phone; tap '^연결 시작$' 10; check '받은 권한으로 연결됨' see '^연결되었습니다$' 40; check '여전히 숨김' hidden

  step 'Wi-Fi 없이 PC로 권한 받기: 새로 설치하고 처음부터'
  adb uninstall $PKG >/dev/null; adb shell svc wifi disable; adb install "$APK" >/dev/null
  check 'Wi-Fi가 꺼짐' wait_for 10 not on_wifi
  open_app; sleep 2; tap '^설정$' 10; tap '^비워 두면 저절로 찾습니다$' 15; type_text 127.0.0.1; tap '^저장$' 10; sleep 1
  check '권한을 물음' ask; tap "$ALLOW" 6; sleep 1; tap "$ALLOW" 4; sleep 2; tap "$OK" 8; sleep 2
  check 'PC로 받는 방법을 먼저 보여 줌' see '^PC로 받기 \(권장\)$' 0; shot permission-pc
  COMMAND=$($UI text . | grep -m1 '^adb shell am instrument'); echo "화면에 나온 명령: $COMMAND"
  check '화면을 대신 조작하는 도구가 권한을 빌림' take_permission -e tool true; attach 25 run_on_pc
  adb shell am force-stop $OTHER_VPN; check '까닭을 알림' see "$TAKEN" 15; tap '^다시 받기$' 10
  check '받는 방법이 다시 나옴' see '^PC로 받기 \(권장\)$' 5
  attach 25 run_on_pc; check '권한을 빌림' borrowed
  check '앱이 다시 열림' see '^연결 시작$' 15; shot permission-pc-done
  kill $PC; sleep 1 # 케이블을 뽑은 것
  link_phone; tap '^연결 시작$' 10
  check '코드를 물음' see '^아이폰의 연결 코드$' 40; type_text 123456; tap "$OK" 8
  check '연결됨' see '^연결되었습니다$' 25; shot connected-pc; check '이름을 숨김' hidden
  step '앱을 강제 종료한 뒤 PC로 다시 받기'
  adb shell am force-stop $PKG; check '권한이 사라짐' wait_for 5 not borrowed
  attach 25 run_on_pc; check '권한을 빌림' borrowed; check '앱이 다시 열림' see '^연결 시작$' 15; tap '^연결 시작$' 10
  check '아무것도 묻지 않고 다시 연결됨' see '^연결되었습니다$' 40; check '여전히 숨김' hidden
  step 'PC로 권한을 받아 쓰던 앱을 업데이트했을 때'
  adb install -r "$APK" >/dev/null; check '권한이 사라짐' wait_for 5 not borrowed
  NEEDED='숨김 Wi-Fi 권한이 필요합니다'; check '다시 받으라고 알림' wait_for 20 noticed "$NEEDED"
  attach 25 run_on_pc; check '권한을 빌림' borrowed; check '알림이 사라짐' wait_for 5 not noticed "$NEEDED"
  adb install -r "$APK" >/dev/null; check '또 업데이트하면 또 알림' wait_for 20 noticed "$NEEDED"
  adb shell cmd statusbar expand-notifications; sleep 2; shot reminder
  check '알림을 누르면 받는 방법이 나옴' eval 'tap "^$NEEDED$" 0 && see "^PC로 받기 \(권장\)$" 10'
  check 'Wi-Fi는 내내 꺼진 채였음' [ "$(adb shell settings get global wifi_on | tr -d '\r')" = 0 ]
fi

finish
