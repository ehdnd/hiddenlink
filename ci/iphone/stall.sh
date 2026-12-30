#!/usr/bin/env bash
cd "$(dirname "$0")/../../iphone/app" || exit 1
build/hiddenlink-cli --port 7894 --code 123456 --egress any --tethering --link bridge100 >server.log 2>&1 &
sleep 3
timeout=780; python3 ../../ci/iphone/stall.py 20 & P=$!
( sleep $timeout; kill $P ) & wait $P
kill %1; tail -5 server.log
