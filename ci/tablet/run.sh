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
waiting() { see '^아이폰을 기다리는 중입니다$' "$1"; }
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
sent() { adb shell su 0 cat "/sys/class/net/$1/statistics/tx_bytes" | tr -d '\r'; }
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
adb shell settings put global hide_error_dialogs 1
SERVICE=$OTHER_VPN/.ScreenReader
state() {
  echo "상태 [$1]: 서비스 $(screen_reader_on && echo 켜짐 || echo 꺼짐), accessibility_enabled=$(adb shell settings get secure accessibility_enabled | tr -d '\r'), 켜 둔 것 $(adb shell settings get secure enabled_accessibility_services | tr -d '\r')"
  adb shell dumpsys accessibility | grep -iE 'ui ?automation|Bound services|Binding services' | cut -c1-200 | head -6
}
turn_on() { adb shell settings put secure enabled_accessibility_services $SERVICE; }
toggle() { adb shell settings delete secure enabled_accessibility_services >/dev/null; sleep 2; turn_on; }
unplug() { adb shell "pkill -f '$1'"; sleep 2; echo "남은 셸 명령: $(adb shell "ps -A -o PID,ARGS | grep '$1'" | head -2)"; }
adb install "$APK" >/dev/null; adb install "$OTHER_VPN_APK" >/dev/null
adb shell pm grant $PKG android.permission.POST_NOTIFICATIONS
step '처음'; state 처음; turn_on; check '접근성 서비스가 켜짐' wait_for 15 screen_reader_on; state '사용자가 켬'
step '옛 방식(플래그 하나)으로 권한을 빌림'
check '다른 앱이 옛 방식으로 권한을 빌림' take_permission; sleep 3; state '빌리는 동안'
unplug '[B]orrower'; sleep 5; state 'PC를 뽑은 뒤'
toggle; sleep 8; state '설정에서 껐다 켠 뒤'
adb logcat -d -v time | grep -iE 'UiAutomationManager|binderDied|NullPointer' | cut -c1-220 | head -12
step '빌린 앱을 끝냄'; adb shell am force-stop $OTHER_VPN; sleep 2; turn_on; sleep 8; state '옛 앱을 끝내고 다시 켠 뒤'
step '히든링크로 권한을 받음'
run_on_pc; check '권한을 빌림' wait_for 25 borrowed; sleep 3; state '히든링크가 빌린 뒤'
unplug '[S]ystemPermission'; sleep 5; state 'PC를 뽑은 뒤'
toggle; sleep 8; state '설정에서 껐다 켠 뒤'
adb shell settings delete secure enabled_accessibility_services >/dev/null; sleep 3; state '사용자가 끔'
adb shell am force-stop $PKG; sleep 3; turn_on; sleep 8; state '히든링크를 강제 종료하고 켬'
adb logcat -d -v time | grep -iE 'UiAutomationManager|binderDied|NullPointer' | cut -c1-220 | tail -12
adb logcat -b crash -d | tail -20 | cut -c1-200
exit $FAILED
