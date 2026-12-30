#!/usr/bin/env bash
# 아이폰 시뮬레이터에서 앱을 켜고 서버 시험을 돌린 뒤 화면을 찍는다. 사용법: simulator.sh <화면 저장 폴더>
set -uo pipefail
SHOTS=$1; mkdir -p "$SHOTS"; cd "$(dirname "$0")/../../iphone/app" || exit 1
APP=$(./build-sim.sh | tail -1); PHONE=app.hiddenlink.phone
DEVICE=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
found = [d for r, ds in json.load(sys.stdin)["devices"].items() if "iOS" in r for d in ds if d["name"].startswith("iPhone")]
print(found[-1]["udid"]); print(found[-1]["name"], file=sys.stderr)')
show() { # 화면 파일을 로그에도 찍는다
  sips -Z 1100 "$SHOTS/$1.png" >/dev/null; echo "@@SHOT $1.png"; base64 -b 1000 -i "$SHOTS/$1.png"; echo '@@END'
}
shot() { xcrun simctl io "$DEVICE" screenshot "$SHOTS/$1.png" >/dev/null 2>&1; show "$1"; }
paired_tablet() { # 앱을 끝내고, 앱이 저장해 둔 짝을 읽는다. 설정은 조금 늦게 파일에 적힌다
  xcrun simctl terminate "$DEVICE" $PHONE; sleep 2
  plutil -extract pairedTablet raw -o - "$(xcrun simctl get_app_container "$DEVICE" $PHONE data)/Library/Preferences/$PHONE.plist" 2>/dev/null
}
xcrun simctl boot "$DEVICE"; xcrun simctl bootstatus "$DEVICE" -b >/dev/null
xcrun simctl install "$DEVICE" "$APP" || exit 1
xcrun simctl launch "$DEVICE" $PHONE; sleep 4; shot off
xcrun simctl terminate "$DEVICE" $PHONE
xcrun simctl launch "$DEVICE" $PHONE -autostart -egress any -port 7890 -code 123456 || exit 1
for _ in $(seq 20); do nc -z 127.0.0.1 7890 && break; sleep 1; done
sleep 2; shot waiting
python3 Tests/test-server.py --code 123456; RESULT=$?
shot connected
xcrun simctl terminate "$DEVICE" $PHONE
# 케이블로 온 접속은 이 iPhone에 주소가 없어도 받는다. 셀룰러 자리는 en0이 대신한다.
xcrun simctl launch "$DEVICE" $PHONE -autostart -tethering -link none -cellular en0 -port 7890 -code 123456; sleep 6; shot cable-waiting
curl -sS -m 20 --retry 5 --retry-all-errors -o /dev/null -w '케이블로 인터넷에: %{http_code}\n' --socks5-hostname tab:123456@127.0.0.1:7890 \
  https://www.apple.com/library/test/success.html || RESULT=1
sleep 2; shot cable-connected
xcrun simctl terminate "$DEVICE" $PHONE
# 에어드롭 통로. 시험 프로그램이 탭이 된다. 에어드롭 창은 탭이 연결되면 저절로 닫혀야 한다.
xcrun simctl ui "$DEVICE" content_size extra-small; xcrun simctl launch "$DEVICE" $PHONE; sleep 3; shot airdrop-unpaired
xcrun simctl ui "$DEVICE" content_size large; xcrun simctl terminate "$DEVICE" $PHONE
python3 Tests/test-server.py --code 123456 --picture "xcrun simctl io $DEVICE screenshot $SHOTS/airdrop-{}.png" \
  --phone "xcrun simctl launch $DEVICE $PHONE -autostart -window -egress any -port 7890 -code 123456 -tablet {tablet}" || RESULT=1
for name in searching connected lost refused; do [ -f "$SHOTS/airdrop-$name.png" ] && show airdrop-$name; done
xcrun simctl terminate "$DEVICE" $PHONE
LOG="$(xcrun simctl get_app_container "$DEVICE" $PHONE data)/Documents/trial.log"; echo '시험 기록:'; cat "$LOG"
grep -o '창이 열림\|통로: 이어짐\|창이 닫힘' "$LOG" | head -3 | tr -d '\n' | grep -q '창이 열림통로: 이어짐창이 닫힘' || { echo '에어드롭 창이 제때 닫히지 않음'; RESULT=1; }
# 카메라로 QR 코드를 찍으면 이런 링크가 열린다. 시스템이 앱을 열어도 되는지 묻는 것은 미리 허락해 둔다.
xcrun simctl spawn "$DEVICE" defaults write com.apple.launchservices.schemeapproval \
  'com.apple.CoreSimulator.CoreSimulatorBridge-->hiddenlink' $PHONE
LINK="hiddenlink://tab?k=$(printf 'A%.0s' {1..86})"
xcrun simctl openurl "$DEVICE" "$LINK"; sleep 6; shot pair-question
[ "$(paired_tablet)" = "$LINK" ] && { echo '묻는 동안 이미 짝을 지었음'; RESULT=1; }
xcrun simctl openurl "$DEVICE" 'hiddenlink://tab?k=wrong'; sleep 6; shot pair-wrong
xcrun simctl terminate "$DEVICE" $PHONE
xcrun simctl launch "$DEVICE" $PHONE -autostart -check -egress cellular -port 7890 -code 123456; sleep 10; shot check
xcrun simctl ui "$DEVICE" appearance dark; sleep 1; shot connected-dark
xcrun simctl terminate "$DEVICE" $PHONE; xcrun simctl ui "$DEVICE" appearance light
# 카메라를 쓸 수 없으면 QR 코드가 나온 탭 화면의 사진으로 짝을 짓는다.
xcrun simctl ui "$DEVICE" content_size extra-small; xcrun simctl launch "$DEVICE" $PHONE -photo "$APP/AppIcon60x60@3x.png"; sleep 4; shot pair-photo-wrong
xcrun simctl ui "$DEVICE" content_size large; xcrun simctl terminate "$DEVICE" $PHONE
xcrun swift Tests/make-qr.swift "$LINK" "$SHOTS/qr.png"; xcrun simctl launch "$DEVICE" $PHONE -photo "$SHOTS/qr.png"; sleep 6; shot pair-photo
[ "$(paired_tablet)" = "$LINK" ] || { echo '사진으로 짝을 짓지 못함'; RESULT=1; }
xcrun simctl spawn "$DEVICE" log show --last 3m --predicate 'process == "HiddenLink"' --style compact 2>/dev/null | grep -i -E 'error|fault|AVAudio|HiddenLink\[' | tail -15 | cut -c1-240
exit $RESULT
