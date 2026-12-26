#!/usr/bin/env bash
# 켜져 있는 에뮬레이터에서 탭 앱을 화면대로 눌러 가며 시험한다. 사용법: run.sh <apk> <화면 저장 폴더>
set -uo pipefail
APK=$1 SHOTS=$2; mkdir -p "$SHOTS"; cd "$(dirname "$0")"
PKG=app.hiddenlink.tab; UI="python3 ../ui.py"
SDK=$(adb shell getprop ro.build.version.sdk | tr -d '\r')
# 정식 빌드의 에뮬레이터는 언어를 바꿀 수 없어 시스템 화면이 영어로 나온다.
ALLOW='^(허용|Allow)$' WIRELESS='^(무선 디버깅|Wireless debugging)$' PAIR='^(페어링 코드로 기기 페어링|Pair device with pairing code)$'
FAILED=0; N=0
step() { echo "--- $*"; }
shot() { # 화면을 파일로 남기고 로그에도 찍는다
  N=$((N + 1)); local file; file="$(printf %02d $N)-$1.png"
  adb exec-out screencap -p >"$SHOTS/$file"; echo "@@SHOT $file"; base64 -w 1000 "$SHOTS/$file"; echo '@@END'
}
check() { if "${@:2}"; then echo "통과: $1"; else echo "실패: $1"; FAILED=1; shot "failed"; $UI text . | head -40; fi; }
tap() { $UI tap "$@"; }
open_app() { # 시작 아이콘을 누른 것
  adb shell am start -W -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -f 0x10200000 -n $PKG/.MainActivity | tail -4
}
borrowed() { adb shell dumpsys activity processes | grep -q "ActiveInstrumentation.*$PKG"; }
wait_for() { for _ in $(seq "$1"); do "${@:2}" && return; sleep 1; done; return 1; }
on_wifi() { adb shell cmd wifi status | grep -q 'connected to'; }
app_log() { adb logcat -d -v time -s HiddenLink:V AndroidRuntime:E; adb logcat -b crash -d | tail -30; }

echo "$(adb shell getprop ro.build.fingerprint) debuggable=$(adb shell getprop ro.debuggable) $(adb shell getprop persist.sys.locale)"
adb install -r "$APK" >/dev/null || exit 1
adb shell svc wifi enable; check '탭이 Wi-Fi에 연결됨' wait_for 40 on_wifi

step '연결 시작'
open_app; sleep 2; shot start
tap '^연결 시작$' 10; sleep 2; shot runtime-permission
tap "$ALLOW" 6; sleep 1; tap "$ALLOW" 4; sleep 2

if [ "$SDK" -ge 36 ]; then
  step '개발자 옵션'
  shot permission-developer; $UI text . | head -30
  adb shell settings put global development_settings_enabled 1 # 빌드번호를 일곱 번 누른 것
  adb shell input keyevent HOME; open_app; sleep 1; shot permission-pairing
  check '무선 디버깅 안내' tap '^무선 디버깅 열기$' 6; sleep 3; shot developer-options
  step '설정에서 무선 디버깅'
  tap "$WIRELESS" 10; sleep 2; shot wireless-off; $UI text . | head -24
  tap '^(무선 디버깅 사용|Use wireless debugging)$' 5; sleep 2; shot allow; $UI text . | head -24
  tap '(항상 허용|Always allow on this network)' 3; tap "$ALLOW" 6; sleep 2; shot wireless-on; $UI text . | head -24
  check '페어링 코드 창 열기' tap "$PAIR" 10; sleep 3; shot code
  CODE=$($UI text . | grep -m1 -o -E '^[0-9]{6}$'); echo "code=$CODE"
  step '알림에 코드 입력'
  adb shell cmd statusbar expand-notifications; sleep 2; shot notification; $UI text . | head -30
  check '알림의 코드 입력 버튼' tap '^코드 입력$' 8; sleep 1
  adb shell input text "${CODE:-0}"; sleep 1; shot typed; adb shell input keyevent 66
  check '권한을 빌림' wait_for 25 borrowed; sleep 2; shot borrowed
  adb shell dumpsys package $PKG | grep -E 'WRITE_SECURE_SETTINGS: granted' | head -2
fi

step 'VPN 허락'
adb shell cmd statusbar collapse; sleep 1; shot vpn; $UI text . | head -20
tap '^(확인|OK)$' 8; sleep 4; shot running; $UI text . | head -30
check 'VPN 허락 뒤 숨김 Wi-Fi가 켜짐' $UI find '켜짐, 이름 숨김 확인됨|연결 프로그램이 멈췄습니다' 15
adb shell dumpsys wifi | grep -E -i 'hiddenSsid|mSsid|SoftApConfig' | head -6 | cut -c1-200
app_log | tail -60 | cut -c1-240
exit $FAILED
