#!/usr/bin/env bash
# 아이폰 시뮬레이터에서 앱을 켜고 서버 시험을 돌린 뒤 화면을 찍는다. 사용법: simulator.sh <화면 저장 폴더>
set -uo pipefail
SHOTS=$1; mkdir -p "$SHOTS"; cd "$(dirname "$0")/../../iphone/app" || exit 1
APP=$(./build-sim.sh | tail -1); PHONE=app.hiddenlink.phone
read -r DEVICE RUNTIME < <(xcrun simctl list devices available -j | python3 -c '
import json, sys
found = [(d, r) for r, ds in json.load(sys.stdin)["devices"].items() if "iOS" in r for d in ds if d["name"].startswith("iPhone")]
print(found[-1][0]["udid"], found[-1][1]); print(found[-1][0]["name"], file=sys.stderr)')
shot() { # 화면을 파일로 남기고 로그에도 찍는다
  xcrun simctl io "$DEVICE" screenshot "$SHOTS/$1.png" >/dev/null 2>&1; sips -Z 1100 "$SHOTS/$1.png" >/dev/null
  echo "@@SHOT $1.png"; base64 -b 1000 -i "$SHOTS/$1.png"; echo '@@END'
}
xcrun simctl boot "$DEVICE"; xcrun simctl bootstatus "$DEVICE" -b >/dev/null
xcrun simctl install "$DEVICE" "$APP" || exit 1
xcrun simctl launch "$DEVICE" $PHONE; sleep 4; shot off
# 상태마다 첫 화면을 찍는다. 로그에는 작게 줄여 남긴다.
snap() { # snap <이름> <실행 인자>...
  local name=$1; shift
  xcrun simctl terminate "$DEVICE" $PHONE 2>/dev/null
  local pid small; small=$(mktemp); pid=$(xcrun simctl launch "$DEVICE" $PHONE "$@" -code 418205 | awk '{print $2}')
  # 시뮬레이터의 앱은 Mac의 프로세스다. 죽었는지 보고, 아직 켜지는 중인 빈 화면(5KB쯤)이면 다시 찍는다.
  # 느린 날에는 첫 화면이 나오기까지 15초가 넘게 걸리기도 한다.
  for _ in $(seq 20); do
    sleep 2; [ -n "$pid" ] && kill -0 "$pid" || break
    xcrun simctl io "$DEVICE" screenshot "$SHOTS/$name.png" >/dev/null 2>&1
    sips -Z 700 -s format jpeg -s formatOptions 60 "$SHOTS/$name.png" --out "$small" >/dev/null
    [ "$(stat -f %z "$small")" -gt 7500 ] || continue
    echo "@@SHOT $name.jpg"; base64 -b 1000 -i "$small"; echo '@@END'; return
  done
  echo "$name 화면을 찍지 못함"; SNAPS=1
}
film() { # film <이름> <명령>   명령이 도는 동안의 화면을 찍는다. 줄이 움직이는 것은 사진으로는 보이지 않는다.
  local file="$SHOTS/$1.mp4" log pid; log=$(mktemp)
  xcrun simctl io "$DEVICE" recordVideo --codec h264 --force "$file" 2>"$log" & pid=$!
  for _ in $(seq 20); do grep -qi started "$log" && break; sleep 0.5; done
  eval "$2"; kill -INT $pid
  for _ in $(seq 20); do kill -0 $pid 2>/dev/null || break; sleep 0.5; done; kill -9 $pid 2>/dev/null
  echo "@@SHOT $1.mp4"; base64 -b 1000 -i "$file"; echo '@@END'
}
SNAPS=0
for state in off waiting noaddress busy code blocked denied vpn silent lost connected call; do snap "show-$state" -show $state; done
snap show-settings -show connected -settings
for state in waiting denied code connected; do snap "land-$state" -show $state -landscape; done
xcrun simctl ui "$DEVICE" appearance dark
for state in off denied code connected; do snap "dark-$state" -show $state; done
xcrun simctl ui "$DEVICE" appearance light
xcrun simctl ui "$DEVICE" content_size accessibility-extra-extra-extra-large
for state in off waiting code blocked connected; do snap "large-$state" -show $state; done
xcrun simctl ui "$DEVICE" content_size large
xcrun simctl terminate "$DEVICE" $PHONE
xcrun simctl launch "$DEVICE" $PHONE -autostart -egress any -port 7890 -code 123456 || exit 1
for _ in $(seq 20); do nc -z 127.0.0.1 7890 && break; sleep 1; done
sleep 2; shot waiting
python3 Tests/test-server.py --code 123456; RESULT=$?
shot connected
# 태블릿이 코드를 묻고, 맞는 코드를 내거나 계속 틀리는 동안 줄이 움직이는 것을 찍는다.
ask() { curl -sS -m 10 -o /dev/null --socks5-hostname "tab:$1@127.0.0.1:7890" https://www.apple.com/library/test/success.html 2>/dev/null; }
for name in motion-connected motion-blocked; do
  xcrun simctl terminate "$DEVICE" $PHONE
  xcrun simctl launch "$DEVICE" $PHONE -autostart -egress any -port 7890 -code 123456
  for _ in $(seq 20); do nc -z 127.0.0.1 7890 && break; sleep 1; done
  sleep 3; [ $name = motion-connected ] && codes=123456 || codes=$(seq 654321 654332)
  film $name 'sleep 1; ask 654321; sleep 3; for code in $codes; do ask $code; done; sleep 3'
done
xcrun simctl terminate "$DEVICE" $PHONE
# 케이블로 온 접속은 이 iPhone에 주소가 없어도, 설정을 바꾸지 않아도 받는다. 셀룰러 자리는 en0이 대신한다.
xcrun simctl launch "$DEVICE" $PHONE -autostart -link none -cellular en0 -port 7890 -code 123456; sleep 6; shot cable-waiting
curl -sS -m 20 --retry 5 --retry-all-errors -o /dev/null -w '케이블로 인터넷에: %{http_code}\n' --socks5-hostname tab:123456@127.0.0.1:7890 \
  https://www.apple.com/library/test/success.html || RESULT=1
sleep 2; shot cable-connected
xcrun simctl terminate "$DEVICE" $PHONE
xcrun simctl launch "$DEVICE" $PHONE -autostart -check -egress cellular -port 7890 -code 123456; sleep 10; shot check
xcrun simctl ui "$DEVICE" appearance dark; sleep 1; shot connected-dark
xcrun simctl spawn "$DEVICE" log show --last 3m --predicate 'process == "HiddenLink"' --style compact 2>/dev/null | grep -i -E 'error|fault|AVAudio|HiddenLink\[' | tail -15 | cut -c1-240
# 가장 작은 화면(375×667)에서도 글과 버튼이 가려지지 않는지 본다.
xcrun simctl shutdown "$DEVICE"
DEVICE=$(xcrun simctl create small com.apple.CoreSimulator.SimDeviceType.iPhone-SE-3rd-generation "$RUNTIME")
xcrun simctl boot "$DEVICE"; xcrun simctl bootstatus "$DEVICE" -b >/dev/null
xcrun simctl install "$DEVICE" "$APP" || exit 1
for state in silent lost code connected call; do snap "small-$state" -show $state; done
snap small-land-silent -show silent -landscape
snap small-settings -show connected -settings
snap small-checking -show silent -check
xcrun simctl ui "$DEVICE" content_size accessibility-extra-extra-extra-large
snap small-large-silent -show silent
[ $SNAPS = 0 ] || RESULT=1
exit $RESULT
