#!/usr/bin/env bash
cd "$(dirname "$0")/../../iphone/app" || exit 1
build/hiddenlink-cli --port 7894 --code 123456 --egress any --tethering --link bridge100 >server.log 2>&1 &
sleep 3
FAILED=0; END=$((SECONDS + 1080))
for i in {1..12}; do
  ((SECONDS > END)) && break
  if python3 Tests/test-server.py --server 127.0.0.1:7894 --code 123456 --cable >one.log 2>&1; then echo "$i ok"; else ((++FAILED)); echo "$i FAILED"; cat one.log; fi
done
echo "되풀이 $((i)) 실패 $FAILED"; kill %1; exit $((FAILED > 0))
