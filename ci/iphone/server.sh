#!/usr/bin/env bash
# build-cli.sh로 만든 명령줄 서버를 켜고 끝에서 끝까지 시험한다.
set -uo pipefail
cd "$(dirname "$0")/../../iphone/app" || exit 1
LOGS=$(mktemp -d); trap 'kill $(jobs -p) 2>/dev/null' EXIT
build/hiddenlink-cli --port 7890 --code 123456 --egress any >"$LOGS/any.log" 2>&1 &
build/hiddenlink-cli --port 7891 --code 123456 --egress cellular >"$LOGS/cellular.log" 2>&1 &
sleep 2
python3 Tests/test-server.py --server 127.0.0.1:7891 --code 123456 --no-cellular; CELLULAR=$?
python3 Tests/test-server.py --server 127.0.0.1:7891 --code 123456 --guessing; GUESSING=$?
python3 Tests/test-server.py --server 127.0.0.1:7890 --code 123456 --slow; ANY=$?
tail -n 3 "$LOGS"/*.log
exit $((CELLULAR + GUESSING + ANY))
