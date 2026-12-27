#!/usr/bin/env bash
# 아이폰 시뮬레이터에서 앱을 켜고 서버 시험을 돌린 뒤 화면을 찍는다. 사용법: simulator.sh <화면 저장 폴더>
set -uo pipefail
SHOTS=$1; mkdir -p "$SHOTS"; cd "$(dirname "$0")/../../iphone/app" || exit 1
APP=$(./build-sim.sh | tail -1); PHONE=app.hiddenlink.phone
DEVICE=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
found = [d for r, ds in json.load(sys.stdin)["devices"].items() if "iOS" in r for d in ds if d["name"].startswith("iPhone")]
print(found[-1]["udid"]); print(found[-1]["name"], file=sys.stderr)')
shot() { # 화면을 파일로 남기고 로그에도 찍는다
  xcrun simctl io "$DEVICE" screenshot "$SHOTS/$1.png" >/dev/null 2>&1; sips -Z 1100 "$SHOTS/$1.png" >/dev/null
  echo "@@SHOT $1.png"; base64 -b 1000 -i "$SHOTS/$1.png"; echo '@@END'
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
xcrun simctl launch "$DEVICE" $PHONE -autostart -check -egress cellular -port 7890 -code 123456; sleep 10; shot check
xcrun simctl terminate "$DEVICE" $PHONE
xcrun simctl launch "$DEVICE" $PHONE -lab; sleep 6
python3 Tests/test-lab.py || RESULT=1
swiftc -swift-version 5 Core/LabBurst.swift Tests/Burst/main.swift -o build/burst && sudo python3 Tests/test-lab-burst.py build/burst || RESULT=1
shot lab
xcrun simctl terminate "$DEVICE" $PHONE
xcrun simctl launch "$DEVICE" $PHONE -lab -share; sleep 8; shot share
python3 Tests/test-lab.py sharing || RESULT=1  # 보내는 창이 떠 있어도 시험은 이어져야 한다
xcrun simctl ui "$DEVICE" appearance dark; sleep 1; shot connected-dark
xcrun simctl spawn "$DEVICE" log show --last 3m --predicate 'process == "HiddenLink"' --style compact 2>/dev/null | grep -i -E 'error|fault|AVAudio|HiddenLink\[' | tail -15 | cut -c1-240
exit $RESULT
