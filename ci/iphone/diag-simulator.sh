#!/bin/bash
# Temporary: the link of AirDrop with the old way to look at the key, each time on a freshly booted device.
cd "$(dirname "$0")/../../iphone/app"
APP=$(./build-sim.sh | tail -1); PHONE=app.hiddenlink.phone
DEVICE=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
found = [d for r, ds in json.load(sys.stdin)["devices"].items() if "iOS" in r for d in ds if d["name"].startswith("iPhone")]
print(found[-1]["udid"])')
export SIMCTL_CHILD_HL_OLD=1
for round in 1 2 3; do
  xcrun simctl shutdown "$DEVICE" 2>/dev/null; xcrun simctl erase "$DEVICE"
  xcrun simctl boot "$DEVICE"; xcrun simctl bootstatus "$DEVICE" -b >/dev/null
  xcrun simctl install "$DEVICE" "$APP" || exit 1
  python3 ../../ci/iphone/diag-watch.py "$DEVICE" & WATCH=$!
  echo "==== round $round $(date +%T)"
  python3 Tests/test-server.py --code 123456 \
    --phone "xcrun simctl launch $DEVICE $PHONE -autostart -window -egress any -port 7890 -code 123456 -tablet {tablet}" 2>&1 | grep '^FAILED\|passed\|^TimeoutError'
  kill $WATCH; wait $WATCH 2>/dev/null
  grep '멈춰 있었음' "$(xcrun simctl get_app_container "$DEVICE" $PHONE data)/Documents/trial.log"
  xcrun simctl terminate "$DEVICE" $PHONE
done
exit 0
