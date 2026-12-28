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
xcrun simctl boot "$DEVICE"; xcrun simctl bootstatus "$DEVICE" -b >/dev/null
xcrun simctl install "$DEVICE" "$APP" || exit 1
xcrun simctl launch "$DEVICE" $PHONE -scan; sleep 6; shot scan-question
xcrun simctl terminate "$DEVICE" $PHONE
xcrun simctl privacy "$DEVICE" revoke camera $PHONE; xcrun simctl launch "$DEVICE" $PHONE -scan; sleep 5; shot scan-denied
xcrun simctl spawn "$DEVICE" defaults write com.apple.launchservices.schemeapproval \
  'com.apple.CoreSimulator.CoreSimulatorBridge-->hiddenlink' $PHONE
xcrun simctl openurl "$DEVICE" "hiddenlink://tab?k=$(printf 'A%.0s' {1..86})"; sleep 6; shot scan-link-while-open
xcrun simctl terminate "$DEVICE" $PHONE
xcrun simctl privacy "$DEVICE" grant camera $PHONE; xcrun simctl launch "$DEVICE" $PHONE -scan; sleep 5; shot scan-granted
exit 0
