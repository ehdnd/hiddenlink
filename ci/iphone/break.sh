#!/usr/bin/env bash
cd "$(dirname "$0")/../../iphone/app" || exit 1
build/hiddenlink-cli --port 7890 --code 123456 --egress any >/tmp/any.log 2>&1 &
sleep 3
python3 ../../ci/iphone/break.py /tmp/any.log
kill %1
grep -v '^TRACE' /tmp/any.log | tail -3
