#!/usr/bin/env bash
# build-cli.sh로 만든 명령줄 서버를 켜고 끝에서 끝까지 시험한다.
set -uo pipefail
cd "$(dirname "$0")/../../iphone/app" || exit 1
LOGS=$(mktemp -d); trap 'kill $(jobs -p) 2>/dev/null' EXIT
build/hiddenlink-cli --port 7890 --code 123456 --egress any >"$LOGS/any.log" 2>&1 & OPEN=$!
build/hiddenlink-cli --port 7891 --code 123456 --egress cellular >"$LOGS/cellular.log" 2>&1 &
# 셀룰러가 없는 Mac에서는 시스템이 셀룰러 길을 주지 않는다. en0을 셀룰러로 여기게 해서 직접 찾은 길을 시험한다.
build/hiddenlink-cli --port 7892 --code 123456 --egress cellular --cellular en0 >"$LOGS/detour.log" 2>&1 &
# lo0에는 주소가 있지만 인터넷이 없다. 된다고 말하면 안 된다.
build/hiddenlink-cli --port 7893 --code 123456 --egress cellular --cellular lo0 >"$LOGS/dead.log" 2>&1 &
# USB나 블루투스로도 받는 iPhone. 개인용 핫스팟을 나눠 주는 bridge100은 아직 없다.
build/hiddenlink-cli --port 7894 --code 123456 --egress any --tethering --link bridge100 >"$LOGS/tethering.log" 2>&1 &
# 앱의 기본값. 케이블은 받고, 개인용 핫스팟을 나눠 쓰는 기기는 받지 않는다.
build/hiddenlink-cli --port 7896 --code 123456 --egress any --wifi --link bridge100 >"$LOGS/closed.log" 2>&1 & SWITCHED=$!
sleep 4
python3 Tests/test-server.py --server 127.0.0.1:7891 --code 123456 --no-cellular; CELLULAR=$?
python3 Tests/test-server.py --server 127.0.0.1:7891 --code 123456 --guessing; GUESSING=$?
python3 Tests/test-server.py --server 127.0.0.1:7890 --code 123456 --slow &&
  python3 Tests/test-server.py --server 127.0.0.1:7890 --code 123456 --open-switch $OPEN; ANY=$?
grep -q 'cellular=detour' "$LOGS/detour.log" && ! grep -q 'cellular=\(detour\|available\)' "$LOGS/cellular.log" "$LOGS/dead.log" &&
  curl -sS -m 20 -o /dev/null -w '직접 찾은 길로 인터넷에: %{http_code}\n' --socks5-hostname tab:123456@127.0.0.1:7892 \
    https://www.apple.com/library/test/success.html; DETOUR=$?
# 케이블로 온 탭은 주소가 없어도 받고, 핫스팟이 생기고 바뀌고 사라져도 끊지 않는다. 코드를 묻고 간 것도 잊지 않는다.
# 핫스팟의 주소가 없는 동안에는 핫스팟으로 온 탭이 있거나 다녀갔다고 하지 않는다. 주소가 돌아오면 지켜 둔 연결도 바로 세지만,
# 탭이 그 뒤로 보낸 것이 없는 연결은 마지막으로 무엇이 지나간 지 20초가 되면 뺀다. 줄 끝의 true와 false는 탭과 끊겼다고 알릴지이다.
STORY="none:withoutCode:true:0:false .*none:wrongCode:true:0:false .*none:connected:true:0:false .*none:absent:false:0:true "
for COUNT in 2 3 4 3 4 3; do STORY+="172.20.10.1:connected:false:$COUNT:false "; done
STORY+=".*172.20.10.17:connected:true:[^ ]*:false .*172.20.10.33:connected:false:1:false 172.20.10.33:absent:false:0:true "
python3 Tests/test-server.py --server 127.0.0.1:7894 --code 123456 --cable && python3 Tests/test-server.py --server 127.0.0.1:7894 --code 123456 &&
  ! grep 'address=none .*tablet=\(connected\|withoutCode\) cable=false' "$LOGS/tethering.log" &&
  sed -En 's/.*address=([^ ]*) .*tablet=([^ ]*) cable=([^ ]*) connections=([^ ]*) lost=([^ ]*) .*/\1:\2:\3:\4:\5/p' "$LOGS/tethering.log" | uniq | tr '\n' ' ' |
    grep -E "$STORY"; TETHERING=$?
((TETHERING)) && cat "$LOGS/tethering.log"
python3 Tests/test-server.py --server 127.0.0.1:7896 --code 123456 --closed-hotspot &&
  grep -q 'address=none .*tablet=connected cable=true' "$LOGS/closed.log" && ! grep -q 'cable=false.*connections=[1-9]' "$LOGS/closed.log" &&
  python3 Tests/test-server.py --server 127.0.0.1:7896 --code 123456 --switch $SWITCHED && ! grep -q 'lost=true' "$LOGS/closed.log"; CLOSED=$?
# 다른 프로그램이 쓰고 있으면 못 연다고 알리고, 비면 저절로 연다.
python3 -c 'import socket, time; busy = socket.create_server(("", 7895)); print("ready", flush=True); time.sleep(60)' >"$LOGS/port.log" & HOLDER=$!
for _ in {1..100}; do [ -s "$LOGS/port.log" ] && break; sleep 0.1; done
build/hiddenlink-cli --port 7895 --code 123456 --egress any --tethering --link none >"$LOGS/busy.log" 2>&1 &
for _ in {1..100}; do grep -q '^not listening: failed' "$LOGS/busy.log" && break; sleep 0.1; done
kill $HOLDER; sleep 3
grep -q '^not listening: failed' "$LOGS/busy.log" &&
  curl -sS -m 20 -o /dev/null -w '비워 준 포트로 인터넷에: %{http_code}\n' --socks5-hostname tab:123456@127.0.0.1:7895 \
    https://www.apple.com/library/test/success.html; BUSY=$?
build/hiddenlink-cli --check --cellular en0 | tee "$LOGS/check.log"
grep -q '^\[en0\] DNS 1.1.1.1: 됨' "$LOGS/check.log" && grep -q '^\[en0\] UDP 소켓: 됨' "$LOGS/check.log" && grep -q '^\[시스템\] DNS 1.1.1.1: 안 됨' "$LOGS/check.log"; CHECK=$?
tail -n 3 "$LOGS"/*.log
echo "끝: $CELLULAR $GUESSING $ANY $DETOUR $TETHERING $CLOSED $BUSY $CHECK"
exit $((CELLULAR + GUESSING + ANY + DETOUR + TETHERING + CLOSED + BUSY + CHECK))
