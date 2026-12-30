#!/usr/bin/env bash
# 입구 시험과 기록 확인을 새로 켠 서버로 되풀이한다.
cd "$(dirname "$0")/../../iphone/app" || exit 1
said() {
  grep -q 'address=172.20.10.1 .*tablet=withoutCode cable=true' "$1" &&
    grep -q 'address=none .*tablet=connected cable=true' "$1" && grep -q 'address=172.20.10.1 .*tablet=connected cable=false' "$1" &&
    ! grep 'address=none .*tablet=\(connected\|withoutCode\) cable=false' "$1" &&
    sed -n 's/.*address=\([^ ]*\) .*tablet=\([^ ]*\) .*connections=\([0-9]*\).*/\1:\2:\3/p' "$1" | uniq | tr '\n' ' ' |
    grep -E '172.20.10.1:withoutCode:0 none:withoutCode:0 .*none:absent:0 172.20.10.1:connected:1 172.20.10.1:connected:0 (172.20.10.1:absent:0 )?172.20.10.1:connected:1 none:absent:0' >/dev/null
}
FAILED=0; i=0; END=$((SECONDS + 1080)); LOG=$(mktemp)
while ((SECONDS < END)); do
  ((++i))
  build/hiddenlink-cli --port 7894 --code 123456 --egress any --tethering --link bridge100 >"$LOG" 2>&1 & SERVER=$!
  sleep 3; from=$SECONDS
  if python3 Tests/test-server.py --server 127.0.0.1:7894 --code 123456 --cable >one.log 2>&1 && said "$LOG"; then echo "$i ok $((SECONDS - from))초"; else
    ((++FAILED)); echo "$i FAILED"; cat one.log "$LOG"; fi
  kill $SERVER; wait $SERVER 2>/dev/null
done
echo "되풀이 $i, 실패 $FAILED"; exit $((FAILED > 0))
