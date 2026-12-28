#!/bin/bash
# Temporary: where does the server queue spend its time, with the old and the new way to look at the tablet's key?
cd "$(dirname "$0")/../../iphone/app"
for way in old new; do
  [ $way = old ] && export HL_OLD=1 || unset HL_OLD
  python3 Tests/test-server.py --code 123456 --phone "build/hiddenlink-cli --port 7896 --code 123456 --egress any --tablet {tablet}" >/tmp/$way.log 2>&1 & TEST=$!
  sleep 14; pid=$(pgrep -x hiddenlink-cli); sample "$pid" 12 1 -file /tmp/$way.txt >/dev/null 2>&1
  wait $TEST; echo "==== $way: $(tail -1 /tmp/$way.log)"
  echo "-- lines about the key, trust and messages to other processes"
  grep -n -i 'pin(of\|pin(from\|oldPin\|SecTrust\|xpc_connection_send_message_with_reply_sync\|securityd_send' /tmp/$way.txt | cut -c1-230 | head -40
  echo "-- our queue"; grep -n 'app.hiddenlink.server' /tmp/$way.txt | cut -c1-200 | head
done
