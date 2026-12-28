#!/bin/bash
# Temporary: on which queues does the program wait for other processes?
cd "$(dirname "$0")/../../iphone/app"
python3 Tests/test-server.py --code 123456 --phone "build/hiddenlink-cli --port 7896 --code 123456 --egress any --tablet {tablet}" >/tmp/new.log 2>&1 & TEST=$!
sleep 14; sample "$(pgrep -x hiddenlink-cli)" 12 1 -file /tmp/new.txt >/dev/null 2>&1
wait $TEST; echo "==== new: $(tail -1 /tmp/new.log)"
python3 ../../ci/iphone/diag-waits.py /tmp/new.txt
