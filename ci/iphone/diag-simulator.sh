#!/bin/bash
# Temporary: the link of AirDrop, each time on a freshly booted device, and a canary that says when the system's trust service hangs.
cd "$(dirname "$0")/../../iphone/app"
APP=$(./build-sim.sh | tail -1); PHONE=app.hiddenlink.phone
DEVICE=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
found = [d for r, ds in json.load(sys.stdin)["devices"].items() if "iOS" in r for d in ds if d["name"].startswith("iPhone")]
print(found[-1]["udid"])')
for round in 1 2 3; do
  xcrun simctl shutdown "$DEVICE" 2>/dev/null; xcrun simctl erase "$DEVICE"
  xcrun simctl boot "$DEVICE"; xcrun simctl bootstatus "$DEVICE" -b >/dev/null
  xcrun simctl install "$DEVICE" "$APP" || exit 1
  python3 ../../ci/iphone/diag-watch.py "$DEVICE" & WATCH=$!
  echo "==== round $round $(date +%T)"
  python3 Tests/test-server.py --code 123456 \
    --phone "xcrun simctl launch $DEVICE $PHONE -autostart -window -egress any -port 7890 -code 123456 -tablet {tablet}" 2>&1 | grep '^FAILED\|passed\|^TimeoutError'
  kill $WATCH; wait $WATCH 2>/dev/null
  LOG="$(xcrun simctl get_app_container "$DEVICE" $PHONE data)/Documents/trial.log"
  echo "stopped: $(grep '멈춰 있었음' "$LOG" | tr '\n' ';')  canary: $(grep -c CANARY "$LOG") times, longest $(grep -o 'CANARY [0-9]*' "$LOG" | sort -k2 -n | tail -1), from $(grep CANARY "$LOG" | head -1 | cut -c1-8) to $(grep CANARY "$LOG" | tail -1 | cut -c1-8)"
  # The phone's own tally while the trust service was away.
  grep -A3 -B3 CANARY "$LOG" | grep -v CANARY | sort -u | head -12
  xcrun simctl terminate "$DEVICE" $PHONE
done
exit 0
