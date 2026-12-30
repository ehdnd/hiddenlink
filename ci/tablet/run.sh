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

step '탭의 인터넷'
netstats; WIFI_USED=$(used 1); VPN_USED=$(used 17); echo "지금까지 기록된 양: Wi-Fi $WIFI_USED, VPN $VPN_USED"
check 'VPN이 열림' vpn
check '웹 요청' fetch 1.1.1.1 / 301
check '웹 요청이 아이폰 자리를 지남' reached_phone '1\.1\.1\.1:80'
check '이름으로 된 웹 요청' fetch connectivitycheck.gstatic.com /generate_204 204
echo "내려받기: $(http archive.ubuntu.com /ubuntu/dists/noble/main/binary-amd64/Packages.gz 8 | wc -c)바이트"
step '탭에 다른 인터넷이 하나도 없을 때'
adb shell svc data disable
check '남은 것은 VPN뿐' wait_for 15 no_other_internet
check '웹 요청' fetch 1.1.1.1 / 301
check '이름으로 된 웹 요청' fetch connectivitycheck.gstatic.com /generate_204 204
check '화면을 떠났다가 와도 연결되어 있음' eval 'leave_and_return; see "^연결되었습니다$" 10'

step '탭의 Wi-Fi 사용량'
netstats; echo "내려받은 뒤 기록된 양: Wi-Fi $(used 1), VPN $(used 17)"
check '쓴 만큼 사용량이 기록되기는 함' [ "$(used 17)" != "$VPN_USED" ]
check 'Wi-Fi 사용량은 그대로임' [ "$(used 1)" = "$WIFI_USED" ]
check '일반 Wi-Fi 경고가 나오지 않음' not warned

ROOT=; adb shell su 0 true 2>/dev/null && ROOT=1 # 정식 빌드의 에뮬레이터에는 su가 없다
if [ "$ROOT" ]; then
  check '숨김 Wi-Fi로 실제로 내보냄' send_over_ap
  check '그래도 Wi-Fi 사용량은 그대로임' not_recorded

  step '엔진이 갑자기 죽었을 때'
  adb shell 'su 0 kill -9 $(pidof libhlengine.so)'
  check 'VPN은 열린 채로 있음' vpn
  check '웹 요청이 다시 됨' wait_for 10 fetch 1.1.1.1 / 301
  check '다시 연결되었다고 나옴' see '^연결되었습니다$' 10
fi

step '연결 끊기'
tap '^연결 끊기$' 10
check '꺼졌다고 나옴' see '^꺼져 있습니다$' 15
check '탭의 Wi-Fi가 켜져 있다고 알려 줌' see "$LEFT_ON" 3; check '화면에 나왔으므로 알림은 없음' not warned
[ -z "$ROOT" ] || { adb shell su 0 am startservice -a $PKG.STOP -n $PKG/.LinkService; sleep 2; check '끊기를 두 번 눌러도 안내가 남음' see "$LEFT_ON" 0; }
tap '^설정$' 10; see '^DNS 서버' 15; tap '^저장$' 5; check '설정을 저장해도 안내가 남음' see "$LEFT_ON" 3
check '숨김 Wi-Fi가 꺼짐' wait_for 10 not hotspot
check '탭이 다시 Wi-Fi에 연결됨' wait_for 40 on_wifi
check 'VPN이 닫힘' wait_for 10 not vpn; shot stopped
netstats; WIFI_USED=$(used 1); check '웹 요청' wait_for 10 fetch 1.1.1.1 / 301; netstats
check '비교: 일반 Wi-Fi로 쓴 양은 기록됨' [ "$(used 1)" != "$WIFI_USED" ]

step '탭의 Wi-Fi를 끈 채로'
adb shell svc wifi disable; check 'Wi-Fi가 꺼짐' wait_for 10 not on_wifi
check '켜져 있다는 안내가 화면에서 바로 사라짐' eval 'see "^꺼져 있습니다$" 5 && not see "$LEFT_ON" 0'
netstats; WIFI_USED=$(used 1); adb reverse --remove tcp:7890 # 아이폰이 아직 오지 않은 것
tap '^연결 시작$' 10; check '숨김 Wi-Fi가 켜지고 아이폰을 기다림' see '^아이폰을 기다리는 중입니다$' 30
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

if [ "$ROOT" ]; then
  step '다른 핫스팟을 쓰고, 탭이 일반 Wi-Fi에도 붙어 있을 때'
  adb shell 'su 0 ip link add hs0 type dummy; su 0 ip addr add 192.168.77.1/24 dev hs0; su 0 ip link set hs0 up' # 핫스팟 자리
  tap '^설정$' 10; check '아까 아래까지 본 설정이 맨 위에서 열림' wait_for 10 see '^다른 핫스팟 사용$' 0
  check '다른 핫스팟을 고름' tap '^다른 핫스팟 사용$' 8; tap '^저장$' 15; sleep 1
  tap '^연결 시작$' 10; check '연결됨' see '^연결되었습니다$' 40
  check '탭은 여전히 일반 Wi-Fi에 붙어 있음' on_wifi
  check '화면이 경고함' see '^탭이 일반 Wi-Fi에도 연결되어 있습니다$' 5; shot other-wifi
  check '알림이 경고함' warned
  echo "VPN의 표시: $(transports)"; check 'VPN에 Wi-Fi 표시가 붙지 않음' [ "$(transports)" = 'Transports: VPN' ]
  netstats; WIFI_USED=$(used 1 2000); VPN_USED=$(used 17 2000) # 2000 = 요청을 보내는 셸
  check '웹 요청' fetch 1.1.1.1 / 301
  echo "내려받기: $(http archive.ubuntu.com /ubuntu/dists/noble/main/binary-amd64/Packages.gz 8 | wc -c)바이트"
  netstats; echo "셸이 쓴 양: Wi-Fi $WIFI_USED → $(used 1 2000), VPN $VPN_USED → $(used 17 2000)"
  check '내려받은 양은 VPN 사용량에만 기록됨' [ "$(used 1 2000)" = "$WIFI_USED" -a "$(used 17 2000)" -gt "$VPN_USED" ]
  adb shell svc wifi disable
  check '일반 Wi-Fi를 끊으면 경고가 사라짐' wait_for 10 not warned; sleep 1
  check '화면의 경고도 사라짐' not see '^탭이 일반 Wi-Fi에도' 0
  check '연결은 이어짐' fetch 1.1.1.1 / 301

  step '다른 핫스팟이 일반 Wi-Fi가 쓰던 인터페이스에 켜졌을 때'
  adb shell su 0 ip link del hs0; adb shell svc wifi enable; check '탭이 다시 Wi-Fi에 연결됨' wait_for 40 on_wifi
  adb shell su 0 cmd wifi start-softap other wpa2 12345678 >/dev/null; check '핫스팟이 켜짐' wait_for 20 hotspot
  wait_for 10 ap_ready || adb shell su 0 ip addr add 192.168.77.1/24 brd + dev "$(ap_name)"
  check '핫스팟을 알아봄' see '^연결되었습니다$' 10
  netstats; WIFI_USED=$(used 1); check '핫스팟으로 실제로 내보냄' send_over_ap
  check 'Wi-Fi 사용량은 그대로임' not_recorded
  tap '^연결 끊기$' 10; check '꺼졌다고 나옴' see '^꺼져 있습니다$' 15; adb shell su 0 cmd wifi stop-softap >/dev/null
  tap '^설정$' 10; check '이 앱이 만들기로 되돌림' tap '^이 앱이 만들기$' 8; tap '^저장$' 15; sleep 1
  check '탭이 다시 Wi-Fi에 연결됨' wait_for 40 on_wifi
fi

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
  check 'VPN이 열림' vpn
  check '웹 요청' fetch 1.1.1.1 / 301
  check '웹 요청이 아이폰 자리를 지남' grep -q 'connects to 1\.1\.1\.1:80' "$AIR_LOG"
  check '이름으로 된 웹 요청' fetch connectivitycheck.gstatic.com /generate_204 204
  check '일반 Wi-Fi에 붙어 있다고 경고함' warned
  adb shell 'su 0 kill -9 $(pidof libhlengine.so)'; check '엔진이 죽어도 VPN은 열린 채로 있음' vpn
  check '웹 요청이 다시 됨' wait_for 10 fetch 1.1.1.1 / 301

  step '에어드롭 통로가 닫혔다가 다시 열림'
  kill $AIR_PID; close_air_link
  check '닫혔다고 나옴' see '^에어드롭 통로가 닫혔습니다$' 10; shot air-closed
  check '다시 화면을 켜 둠' keeps_screen_on
  open_air_link; check '통로만 돌아와서는 이어진 것으로 치지 않음' see '^아이폰과 연결이 끊겼습니다$' 8; close_air_link
  check '알림으로도 알림' wait_for 20 notified 5; sleep 1; shot air-lost; sleep 8 # 뜬 알림이 화면 위쪽을 가린다
  tap '^탭의 공유 창 열기$' 10; check '공유 창이 열림' wait_for 20 share_window
  tap '^(Quick Share|Nearby Share|Nearby)$' 8; check '그 창에서 Quick Share가 열림' wait_for 10 quick_share
  tap '^(계속|Continue)$' 8; sleep 8; shot air-quick-share # 기기를 찾는 중인 다른 앱의 창도 닫을 줄 알아야 한다
  in_front && { echo 'Quick Share가 스스로 닫힘'; tap '^탭의 공유 창 열기$' 10; wait_for 20 share_window; }
  turn 1; open_air_link; sleep 2; start_air_phone "$OLD_CODE" # 창이 열려 있는 동안 탭을 돌려도 닫을 줄 알아야 한다
  check '아이폰이 들어오면 공유 창이 저절로 닫힘' wait_for 40 in_front
  check 'Quick Share가 뒤에 남아 있지도 않음' wait_for 10 not quick_share
  check '다시 연결됨' see '^연결되었습니다$' 10; shot air-portrait; turn 0
  check '닫혔다는 알림도 사라짐' not notified 5
  adb shell input keyevent SLEEP; sleep 4; adb shell input keyevent WAKEUP; sleep 1; adb shell wm dismiss-keyguard
  check '화면을 껐다 켜도 이어져 있음' see '^연결되었습니다$' 10

  step '짝 새로 만들기'
  tap '^설정$' 10; check '짝 새로 만들기를 고름' tap '^짝 새로 만들기$' 8; sleep 1; shot air-new-pairing; tap '^저장$' 15
  check '연결이 끊기고 새로 기다림' see '^아이폰을 기다리는 중입니다$' 15; sleep 3
  kill $AIR_PID; start_air_phone "$OLD_CODE" 1; sleep 5; kill $AIR_PID
  check '전에 짝을 지은 아이폰은 들어오지 못함' not vpn
  start_air_phone "$(air_code)"; check '새로 짝을 지은 아이폰은 들어옴' see '^연결되었습니다$' 40
  adb shell "su 0 sh -c 'cd /data/data/$PKG/files; cp trial.txt kept; yes | head -c 180000 >>trial.txt'" # 가득 찬 기록도 복사되어야 한다
  check '시험 기록 복사하기' tap '^시험 기록 복사하기$' 8; sleep 1; shot air-copied; sleep 8 # 복사했다는 창이 버튼을 가릴 수 있다
  adb shell "su 0 sh -c 'cd /data/data/$PKG/files; cat kept >trial.txt; rm kept'"
fi

step '에어드롭 통로 끊기'
tap '^연결 끊기$' 10; check '꺼졌다고 나옴' see '^꺼져 있습니다$' 15; sleep 2
check '화면을 더 켜 두지 않음' not keeps_screen_on
check '통로에 필요한 탭의 Wi-Fi를 끄라고 하지 않음' eval 'on_wifi && not see "$LEFT_ON" 0 && not warned'
if [ "$ROOT" ]; then
  kill $AIR_PID; close_air_link; adb forward --remove tcp:7891
  app_file files/trial.txt >"$SHOTS/trial.txt"; cat "$SHOTS/trial.txt"
  for line in '시작\. 히든링크 1\.' '통로가 생김: mosey0, MTU 1450' '탭을 알리기 시작함: 포트 [0-9]+$' '엔진 상태: UP' 'VPN 열림' 'VPN 닫힘' \
    '아이폰 앱의 답이 들림' '통로가 사라짐: [0-9]+초' '탭의 공유 창을 엶' '아이폰을 만나 탭의 공유 창을 닫으려 함' '탭 화면 꺼짐' '탭 화면 켜짐' \
    '공유할 파일을 읽은 앱: ' '이 앱의 화면이 가려짐' '이 앱의 화면이 앞에 나옴' '엔진: connections from the phone' '엔진 종료: 137$' \
    '1분 동안 받음 [0-9.]+ MB' '적힌 양 [0-9.]+ MB' '배터리 [0-9]+%' '■ 끝$'; do
    check "시험 기록에 있음: $line" grep -q -E "$line" "$SHOTS/trial.txt"
  done
  check '시험 기록에 공유 창을 연 만큼 닫힌 것도 있음' [ "$(grep -c '공유 창을 엶' "$SHOTS/trial.txt")" = "$(grep -c '공유 창이 닫힘' "$SHOTS/trial.txt")" ]
  check '시험 기록에 주소와 짝을 짓는 값이 없음' not grep -E "fe80|127\.0\.0\.1|1\.1\.1\.1|$OLD_CODE|$(air_code)" "$SHOTS/trial.txt"
fi
tap '^설정$' 10; check '이 앱이 만들기로 되돌림' tap '^이 앱이 만들기$' 8; tap '^저장$' 15; sleep 1
check '시험 기록은 되돌린 뒤에도 복사할 수 있음' see '^시험 기록 복사하기$' 8

if [ "$ROOT" ]; then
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
  adb shell su 0 ip -4 addr flush dev "$(ap_name)"; adb shell ip -4 -o addr; check '주소가 사라짐' not ap_ready
  check '연결되지 않았다고 나옴' see '^숨김 Wi-Fi를 켜는 중입니다$' 8
  check '다시 켜서 연결됨' see '^연결되었습니다$' 40; check '여전히 숨김' hidden
  tap '^연결 끊기$' 10; check '꺼졌다고 나옴' see '^꺼져 있습니다$' 15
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
  check '남아 있던 무선 디버깅까지 끔' wait_for 10 debugging_off
  adb shell am force-stop $PKG; adb shell settings put global adb_wifi_enabled 1; sleep 3 # 사용자가 켠 것
  open_app; check '권한을 혼자 다시 빌림' wait_for 60 borrowed; sleep 3
  check '사용자가 켠 무선 디버깅은 그대로 둠' not debugging_off; adb shell settings put global adb_wifi_enabled 0
  tap '^연결 시작$' 10; check '다시 연결됨' see '^연결되었습니다$' 40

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
    tap '^연결 시작$' 10; check '받은 권한으로 연결됨' see '^연결되었습니다$' 40; check '여전히 숨김' hidden
    adb shell cmd wifi list-networks
  fi

  step '전에 페어링한 탭에서 PC로 권한 받기'
  adb shell svc wifi disable; adb shell am force-stop $PKG; check '권한이 사라짐' wait_for 5 not borrowed
  open_app; check 'Wi-Fi가 없으면 권한이 필요하다고 알림' wait_for 20 notified 2
  tap '^설정$' 10; tap '^에어드롭 통로 \(시험\)$' 8; tap '^저장$' 15
  check '그 권한이 필요 없는 방식을 고르면 알림이 사라짐' wait_for 10 not notified 2
  tap '^설정$' 10; tap '^이 앱이 만들기$' 8; tap '^저장$' 15; sleep 1; adb shell am force-stop $PKG
  adb shell am instrument -w $PKG/.SystemPermission >/dev/null 2>&1 &
  check '권한을 빌림' wait_for 25 borrowed; check '앱이 다시 열림' see '^연결 시작$' 15
  sleep 3; check '권한이 필요하다는 알림이 남지 않음' eval '! adb shell dumpsys notification --noredact | grep "NotificationRecord.*pkg=$PKG" | grep "id=[23] "'
  tap '^연결 시작$' 10; check '연결됨' see '^연결되었습니다$' 40; check '여전히 숨김' hidden

  step 'Wi-Fi 없이 PC로 권한 받기: 새로 설치하고 처음부터'
  adb uninstall $PKG >/dev/null; adb shell svc wifi disable; adb install "$APK" >/dev/null
  check 'Wi-Fi가 꺼짐' wait_for 10 not on_wifi
  open_app; sleep 2; tap '^설정$' 10; tap '^비워 두면 저절로 찾습니다$' 15; type_text 127.0.0.1; tap '^저장$' 10; sleep 1
  tap '^연결 시작$' 10; sleep 2; tap "$ALLOW" 6; sleep 1; tap "$ALLOW" 4; sleep 2; tap "$OK" 8; sleep 2
  check 'PC로 받는 방법을 먼저 보여 줌' see '^PC로 받기 \(권장\)$' 0; shot permission-pc
  COMMAND=$($UI text . | grep -m1 '^adb shell am instrument'); echo "화면에 나온 명령: $COMMAND"
  $COMMAND >/dev/null 2>&1 & PC=$!
  check '권한을 빌림' wait_for 25 borrowed
  check '앱이 다시 열림' see '^연결 시작$' 15; shot permission-pc-done
  kill $PC; sleep 1 # 케이블을 뽑은 것
  link_phone; tap '^연결 시작$' 10
  check '코드를 물음' see '^아이폰의 연결 코드$' 40; type_text 123456; tap "$OK" 8
  check '연결됨' see '^연결되었습니다$' 25; shot connected-pc; check '이름을 숨김' hidden
  step '앱을 강제 종료한 뒤 PC로 다시 받기'
  adb shell am force-stop $PKG; check '권한이 사라짐' wait_for 5 not borrowed
  $COMMAND >/dev/null 2>&1 &
  check '권한을 빌림' wait_for 25 borrowed; check '앱이 다시 열림' see '^연결 시작$' 15; tap '^연결 시작$' 10
  check '아무것도 묻지 않고 다시 연결됨' see '^연결되었습니다$' 40; check '여전히 숨김' hidden
  check 'Wi-Fi는 내내 꺼진 채였음' [ "$(adb shell settings get global wifi_on | tr -d '\r')" = 0 ]
fi

step '앱의 기록'
check '앱이 죽거나 응답하지 않은 적이 없음' not broke
adb logcat -d -v time -s HiddenLink:V AndroidRuntime:E | tail -60 | cut -c1-240
adb logcat -b crash -d | tail -30
tail -n 30 "$PHONE_LOG" | tr '\r' '\n' | tail -30
exit $FAILED
