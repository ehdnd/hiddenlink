#!/usr/bin/env bash
# 켜져 있는 에뮬레이터에서 탭 앱을 화면대로 눌러 가며 시험한다. 아이폰 자리는 이 컴퓨터에서 도는 hiddenlink.py가 맡고, 아이폰이
# 먼저 접속해 오는 에어드롭 통로에서는 엔진과 함께 만든 프로그램(engine/internal/fakephone/phone)이 맡는다.
# 사용법: run.sh <apk> <화면 저장 폴더> <먼저 접속해 오는 아이폰>
set -uo pipefail
APK=$1 SHOTS=$2 AIR_PHONE=$3; mkdir -p "$SHOTS"; cd "$(dirname "$0")" || exit 1
PKG=app.hiddenlink.tab; UI="python3 ../ui.py"; PHONE_LOG="$SHOTS/phone.log"; AIR_LOG="$SHOTS/air-phone.log"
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
  if "${@:2}"; then echo "통과: $1"; return; fi
  echo "실패: $1"; FAILED=1; shot failed; $UI text . | head -40
  adb logcat -d -v time -s HiddenLink:V | tail -15 | cut -c1-240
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
on_wifi() { adb shell cmd wifi status | grep 'connected to' >/dev/null; }
pairing_kept() { [ "$(adb shell settings get global adb_allowed_connection_time | tr -d '\r')" = 0 ]; }
borrowed() { adb shell dumpsys activity processes | grep "ActiveInstrumentation.*$PKG" >/dev/null; }
hotspots() { # 지금 켜져 있는 AP의 기록. 이미 꺼진 AP의 기록은 Graveyard 아래에 있다
  adb shell dumpsys wifi >"$SHOTS/wifi.txt"
  sed -n '/^Dump of WifiActiveModeWarden/,/Dump of ActiveModeWarden.Graveyard/p' "$SHOTS/wifi.txt" | sed -n '/Dump of SoftApManager/,/^$/p'
}
hotspot() { hotspots | grep 'Dump of SoftApManager' >/dev/null; }
hidden() { local found; found=$(hotspots | grep -i -o -E 'hiddenSsid[ =:]+(true|false)' | sort -u); echo "$found"; [[ $found == *true && $found != *false* ]]; }
vpn() { adb shell ip -o link | grep ' tun0:' >/dev/null; }
no_other_internet() { adb shell dumpsys connectivity | grep 'Active default network: none' >/dev/null; }
debugging_off() { [ "$(adb shell settings get global adb_wifi_enabled | tr -d '\r')" != 1 ]; }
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
fetch() { http "$1" "$2" | head -1 | grep " $3 "; }
netstats() { # 데이터 사용량을 파일에 적어 둔다
  adb shell dumpsys netstats --poll >/dev/null; adb shell dumpsys netstats --full --uid >"$SHOTS/netstats.txt"
}
used() { python3 netstats.py "$@" <"$SHOTS/netstats.txt"; } # <종류> [uid]
transports() { # VPN에 붙은 네트워크 표시
  adb shell dumpsys connectivity | grep -o 'NetworkAgentInfo{.*' | grep -o -m1 'Transports: [A-Z_|]*VPN[A-Z_|]*'
}
notified() { adb shell dumpsys notification --noredact | grep "NotificationRecord.*pkg=$PKG" | grep "id=$1 " >/dev/null; }
warned() { notified 4; }
LEFT_ON='^탭의 일반 Wi-Fi가 켜져 있습니다$'
ap_name() { hotspots | sed -n 's/^ *mApInterfaceName: *//p' | head -1; }
ap_broadcast() { adb shell ip -4 -o addr show dev "$(ap_name)" | sed -n 's/.* brd \([0-9.]*\) .*/\1/p' | head -1; }
ap_ready() { [ "$(ap_broadcast)" ]; }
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
open_air_link() { adb shell 'su 0 ip link add mosey0 type dummy; su 0 ip link set mosey0 mtu 1450 multicast on up'; } # 에어드롭 통로 자리
close_air_link() { adb shell su 0 ip link del mosey0; }
answer_as_phone() { # 아이폰 앱이 통로에서 하는 mDNS 답
  printf '\0\0\204\0\0\0\0\1\0\0\0\0\13_hiddenlink\4_tcp\5local\0\0\14\0\1' >"$SHOTS/answer"
  adb push "$SHOTS/answer" /data/local/tmp/answer >/dev/null; rm "$SHOTS/answer"
  adb shell "su 0 sh -c 'timeout 2 nc -u ff02::fb%mosey0 5353 </data/local/tmp/answer; rm /data/local/tmp/answer'" # nc는 스스로 끝나지 않는다
}
app_file() { adb shell su 0 cat "/data/data/$PKG/$1"; }
air_code() { app_file shared_prefs/settings.xml | sed -n 's/.*name="air_code">\([^<]*\)<.*/\1/p'; }
start_air_phone() { # <QR 코드의 값> [열어 둘 연결 수]. 탭이 마지막으로 알린 포트로 접속한다
  adb forward tcp:7891 "tcp:$(app_file files/trial.txt | sed -n 's/.*탭을 알리기 시작함: 포트 //p' | tail -1)" >/dev/null
  "$AIR_PHONE" -tablet "hiddenlink://tab?k=$1" -connect 127.0.0.1:7891 -spare "${2:-16}" >>"$AIR_LOG" 2>&1 & AIR_PID=$!
}
share_window() { adb shell dumpsys window | grep mCurrentFocus | grep -i -E 'chooser|resolver' >/dev/null; }
awake() { adb shell dumpsys power | grep 'mWakefulness=Awake' >/dev/null; }
keeps_screen_on() { adb shell dumpsys power | grep "SCREEN_DIM_WAKE_LOCK.*'hiddenlink:air'" >/dev/null; }
quick_share() { adb shell dumpsys activity activities | grep 'Hist .*nearby' >/dev/null; } # 다른 화면에 가려져 있어도 찾는다
turn() { adb shell "settings put system accelerometer_rotation 0; settings put system user_rotation $1"; sleep 3; } # 0은 가로, 1은 세로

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
  check '무선 디버깅 안내' tap '^무선 디버깅 열기$' 6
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
  check '무선 디버깅은 사용자가 켠 그대로 둠' not debugging_off
  check '페어링이 7일 뒤에 지워지지 않게 함' wait_for 10 pairing_kept
  adb shell cmd statusbar collapse; sleep 1; shot borrowed
}

echo "$(adb shell getprop ro.build.fingerprint) debuggable=$(adb shell getprop ro.debuggable) $(adb shell getprop persist.sys.locale)"
# 느린 컴퓨터에서는 홈 화면이 응답하지 않는다는 창이 떠서 앱을 덮는다. 창 없이 바로 끝내게 한다. 이 앱의 오류는 맨 끝에서 기록으로 확인한다.
adb shell settings put global hide_error_dialogs 1
adb install -r "$APK" >/dev/null || exit 1
adb shell svc wifi enable
wait_for 15 on_wifi || adb shell cmd wifi connect-network AndroidWifi open # 저절로 붙지 않는 판(15)이 있다
check '탭이 Wi-Fi에 연결됨' wait_for 40 on_wifi
python3 ../../iphone/hiddenlink.py --port 7890 --code 123456 --egress none --listen 127.0.0.1 --verbose >"$PHONE_LOG" 2>&1 &
trap 'kill $(jobs -p) 2>/dev/null' EXIT
link_phone() { adb reverse tcp:7890 tcp:7890 >/dev/null; } # 탭의 127.0.0.1:7890이 곧 아이폰 자리다. 탭의 인터넷을 끊어도 이어져 있다
link_phone

step '아이폰 주소를 이 컴퓨터로 정하기'
open_app; sleep 2; shot start
tap '^설정$' 10; tap '^비워 두면 저절로 찾습니다$' 15
type_text 127.0.0.1; shot settings
check '주소가 그대로 들어감' see '^127\.0\.0\.1$' 3; tap '^저장$' 10; sleep 1

step '연결 시작'
tap '^연결 시작$' 10; sleep 2; shot runtime-permission
tap "$ALLOW" 6; sleep 1; tap "$ALLOW" 4; sleep 2
step 'VPN 허락'
shot vpn; check '시스템이 VPN을 허락받음' tap "$OK" 8; sleep 2
[ "$SDK" -lt 36 ] || get_permission
check '숨김 Wi-Fi가 켜짐' wait_for 20 hotspot
check '시스템이 이름을 숨긴 것으로 기록함' hidden

step '연결 코드'
check '코드를 물음' see '^아이폰의 연결 코드$' 25; type_text 123456; shot link-code
tap "$OK" 8; check '연결됨' see '^연결되었습니다$' 25; shot connected
check '앱도 숨김을 확인함' see '켜짐, 이름 숨김 확인됨' 5

ROOT=1
step '모바일 인터페이스를 누가 쓰는가'
who() { adb shell dumpsys connectivity | grep -o 'NetworkAgentInfo{.*' | grep -o 'network{[0-9]*}\|ni{[^}]*}\|InterfaceName: [a-z0-9]*' | tr '\n' ' '; echo; }
who; adb shell ip -4 -o addr
for turn in 1 2 3 4; do
  adb shell svc data disable; echo "$turn: 데이터 끔 $(adb shell date +%T)"
  for _ in $(seq 12); do who; sleep 2; done | uniq -c
  adb shell svc data enable; echo "$turn: 데이터 켬 $(adb shell date +%T)"
  for _ in $(seq 5); do who; sleep 2; done | uniq -c
done
adb shell svc data disable; sleep 5; who; adb shell ip -4 -o addr
adb logcat -d -v time -s HiddenLink:V | grep '탭이 만든' | cut -c1-240
tap '^연결 끊기$' 10; check '꺼졌다고 나옴' see '^꺼져 있습니다$' 15
check '탭이 다시 Wi-Fi에 연결됨' wait_for 40 on_wifi

step '에어드롭 통로 고르기'
adb shell settings put global bluetooth_on 1 # 앱은 스위치만 본다. 블루투스가 꺼진 채로 나오는 판이 있다
tap '^설정$' 10; check '에어드롭 통로를 고름' tap '^에어드롭 통로 \(시험\)$' 8
check '쓰지 않는 칸은 숨김' eval 'see "^짝 새로 만들기$" 5 && not see "^(비밀번호|주파수|아이폰의 포트)$" 0'; shot air-settings
tap '^저장$' 15; check '짝을 지을 QR 코드가 나옴' see '^아이폰과 짝을 짓는 QR 코드$' 8; shot air-steps
check '통로에 필요한 탭의 Wi-Fi를 끄라던 안내가 사라짐' not see "$LEFT_ON" 0
tap '^연결 시작$' 10; check '통로를 기다림' see '^에어드롭 통로를 기다리는 중입니다$' 10; shot air-waiting
check '기다리는 동안 화면을 켜 둠' keeps_screen_on
sleep 8 # 일반 Wi-Fi 경고가 알림으로 떠 있는 동안에는 앱의 버튼이 눌리지 않는 판(17)이 있다
check '탭의 공유 창 열기를 누름' tap '^탭의 공유 창 열기$' 10; check '공유 창이 열림' wait_for 20 share_window; sleep 2; shot air-share
in_front || adb shell input keyevent BACK; check '창을 닫으면 앱으로 돌아옴' wait_for 10 in_front
adb shell settings put global bluetooth_on 0
check '블루투스가 꺼지면 켜라고 함' see '^탭의 Wi-Fi와 블루투스를 켜 주세요$' 10; shot air-off
adb shell settings put global bluetooth_on 1; check '켜면 다시 기다림' see '^에어드롭 통로를 기다리는 중입니다$' 10

if [ "$ROOT" ]; then
  step '에어드롭 통로가 열리고 아이폰이 들어옴'
  open_air_link; check '통로가 열린 것을 알아봄' see '^아이폰을 기다리는 중입니다$' 10; shot air-open
  sleep 2; SENT=$(sent mosey0); sleep 4; echo "통로로 나간 양: $SENT → $(sent mosey0)"
  check '통로에 탭을 계속 알림' [ "$(sent mosey0)" -gt $((SENT + 1000)) ]
  answer_as_phone
  # 사용자는 아이폰만 만진다. 화면을 읽는 시험 도구도 화면을 만지므로 그동안에는 쓰지 않는다
  adb shell 'svc power stayon false; settings put system screen_off_timeout 10000'; sleep 13
  check '탭을 만지지 않아도 화면이 켜져 있음' awake
  OLD_CODE=$(air_code); start_air_phone "$OLD_CODE"; wait_for 40 not keeps_screen_on; sleep 1
  check '이어진 순간 화면이 꺼지지 않음' awake; adb shell 'svc power stayon true; settings put system screen_off_timeout 600000'
  check '연결됨' see '^연결되었습니다$' 40; shot air-connected
  check '이어지면 화면이 꺼지게 둠' not keeps_screen_on
fi
adb logcat -d -v time -s HiddenLink:V AndroidRuntime:E | tail -60 | cut -c1-240
exit $FAILED
