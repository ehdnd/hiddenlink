#!/usr/bin/env bash
# build-cli.sh로 만든 명령줄 서버를 켜고 끝에서 끝까지 시험한다.
set -uo pipefail
cd "$(dirname "$0")/../../iphone/app" || exit 1
LOGS=$(mktemp -d); trap 'kill $(jobs -p) 2>/dev/null' EXIT
build/hiddenlink-cli --port 7890 --code 123456 --egress any >"$LOGS/any.log" 2>&1 &
build/hiddenlink-cli --port 7891 --code 123456 --egress cellular >"$LOGS/cellular.log" 2>&1 &
# 셀룰러가 없는 Mac에서는 시스템이 셀룰러 길을 주지 않는다. en0을 셀룰러로 여기게 해서 직접 찾은 길을 시험한다.
build/hiddenlink-cli --port 7892 --code 123456 --egress cellular --cellular en0 >"$LOGS/detour.log" 2>&1 &
# lo0에는 주소가 있지만 인터넷이 없다. 된다고 말하면 안 된다.
build/hiddenlink-cli --port 7893 --code 123456 --egress cellular --cellular lo0 >"$LOGS/dead.log" 2>&1 &
sleep 2
python3 Tests/test-server.py --server 127.0.0.1:7891 --code 123456 --no-cellular; CELLULAR=$?
python3 Tests/test-server.py --server 127.0.0.1:7891 --code 123456 --guessing; GUESSING=$?
python3 Tests/test-server.py --server 127.0.0.1:7890 --code 123456 --slow; ANY=$?
grep -q 'cellular=detour' "$LOGS/detour.log" && ! grep -q 'cellular=\(detour\|available\)' "$LOGS/cellular.log" "$LOGS/dead.log" &&
  curl -sS -m 20 -o /dev/null -w '직접 찾은 길로 인터넷에: %{http_code}\n' --socks5-hostname tab:123456@127.0.0.1:7892 \
    https://www.apple.com/library/test/success.html; DETOUR=$?
build/hiddenlink-cli --check --cellular en0 | tee "$LOGS/check.log"
grep -q '^\[en0\] DNS 1.1.1.1: 됨' "$LOGS/check.log" && grep -q '^\[en0\] UDP 소켓: 됨' "$LOGS/check.log" && grep -q '^\[시스템\] DNS 1.1.1.1: 안 됨' "$LOGS/check.log"; CHECK=$?
tail -n 3 "$LOGS"/*.log
echo "끝: $CELLULAR $GUESSING $ANY $DETOUR $CHECK"
exit $((CELLULAR + GUESSING + ANY + DETOUR + CHECK))
