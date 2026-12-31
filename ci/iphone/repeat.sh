#!/usr/bin/env bash
# server.sh에서 입구를 보는 줄들을 새로 켠 서버로 되풀이한다.
cd "$(dirname "$0")/../../iphone/app" || exit 1
sed -n '/^STORY="none/,/CLOSED=\$?$/p' ../../ci/iphone/server.sh | sed 's# && python3 Tests/test-server.py --server 127.0.0.1:7894 --code 123456 &&$# \&\&#' >lines.sh; wc -l lines.sh
(($(wc -l <lines.sh) < 10)) && { echo "줄을 찾지 못함"; exit 1; }
FAILED=0; i=0; END=$((SECONDS + 1080))
while ((SECONDS < END)); do
  ((++i)); LOGS=$(mktemp -d); from=$SECONDS
  build/hiddenlink-cli --port 7890 --code 123456 --egress any >"$LOGS/any.log" 2>&1 & OPEN=$!
  build/hiddenlink-cli --port 7894 --code 123456 --egress any --tethering --link bridge100 >"$LOGS/tethering.log" 2>&1 & TETHERED=$!
  build/hiddenlink-cli --port 7896 --code 123456 --egress any --wifi --link bridge100 >"$LOGS/closed.log" 2>&1 & SWITCHED=$!
  sleep 3
  TETHERING=9 CLOSED=9; source lines.sh >one.log 2>&1
  python3 Tests/test-server.py --server 127.0.0.1:7890 --code 123456 --open-switch $OPEN >>one.log 2>&1; OTHERS=$?
  echo "$i $((TETHERING + CLOSED + OTHERS)) $((SECONDS - from))초"
  ((TETHERING + CLOSED + OTHERS)) && { ((++FAILED)); cat one.log "$LOGS"/*.log; }
  ((i == 1)) && cat one.log
  kill $OPEN $TETHERED $SWITCHED; wait $OPEN $TETHERED $SWITCHED 2>/dev/null
done
echo "되풀이 $i, 실패 $FAILED"; exit $((FAILED > 0))
