#!/usr/bin/env bash
# Runs the probe app on the emulator against a fake iPhone on the emulator's virtual Bluetooth.
set -uo pipefail
cd "$(dirname "$0")"; P=app.hiddenlink.bleprobe
python3 -m venv /tmp/bv && /tmp/bv/bin/pip install -q 'bumble[android]' 2>&1 | tail -2
echo "=== emulator"; "$ANDROID_HOME/emulator/emulator" -version 2>/dev/null | head -2; ls -la "${XDG_RUNTIME_DIR:-/tmp}" /tmp 2>/dev/null | grep -i netsim; ps aux | grep -i '[n]etsim' | cut -c1-200
cat "${XDG_RUNTIME_DIR:-/tmp}/netsim.ini" /tmp/netsim.ini 2>/dev/null
"$ANDROID_HOME/emulator/netsim" devices 2>&1 | head -20
echo "=== features"; adb shell pm list features | grep -iE 'wifi|bluetooth|uwb'
echo "=== bluetooth"; adb shell cmd bluetooth_manager enable; sleep 5; adb shell settings get global bluetooth_on; adb shell dumpsys bluetooth_manager | head -40 | cut -c1-160
echo "=== shell commands: wifi"; adb shell cmd wifi help | cut -c1-240
echo "=== shell commands: wifiaware"; adb shell cmd wifiaware help 2>&1 | cut -c1-240 | head -60
echo "=== shell commands: bluetooth"; adb shell cmd bluetooth_manager help 2>&1 | head -40
adb install -r out/probe.apk
for p in BLUETOOTH_ADVERTISE BLUETOOTH_CONNECT BLUETOOTH_SCAN; do adb shell pm grant $P android.permission.$p; done
fail=0
logs() { adb logcat -d | grep -iE 'bleprobe|bt_|l2c|acl|gatt|hci|bluetooth' | grep -v WifiThroughput; }
try() { # try <name> <role of the tablet> <options of peer.py...>
  local name=$1 role=$2 other=central; shift 2; [ $role = central ] && other=peripheral
  echo "=== $name: tablet $role, iPhone $other $*"
  adb logcat -c
  if [ $role = peripheral ]; then
    timeout 60 adb shell am instrument -r -w -e role $role $P/.Probe >/tmp/app.log 2>&1 & app=$!
    sleep 3; timeout 50 /tmp/bv/bin/python peer.py android-netsim $other "$@" >/tmp/peer.log 2>&1
  else
    timeout 60 /tmp/bv/bin/python peer.py android-netsim $other "$@" >/tmp/peer.log 2>&1 & peer=$!
    sleep 3; timeout 60 adb shell am instrument -r -w -e role $role $P/.Probe >/tmp/app.log 2>&1 & app=$!
    wait $peer
  fi
  wait $app; grep -a ' peer: ' /tmp/peer.log | cut -c1-200; grep -v ' peer: ' /tmp/peer.log | cut -c1-160 | sort | uniq -c | sort -rn | head -8
  grep -a 'stream=' /tmp/app.log | sed 's/.*stream=/tablet: /'
  grep -aq 'result ok' /tmp/app.log && { echo "PASS $name"; return; }
  echo "FAIL $name"; fail=1
  echo '--- drops and errors in the log of the tablet'; logs | grep -iE 'drop|congest|overflow|discard|exceed| E | W |error' | sed 's/^[0-9-]* [0-9:.]* *[0-9]* *[0-9]* //' | cut -c1-200 | sort | uniq -c | sort -rn | head -30
}
try 'as fast as possible' central
try 'paced 1000' peripheral --pace 1000 --sdu 240
try 'paced 1400, long units' peripheral --pace 1400 --sdu 2000
try 'as fast as possible' peripheral
exit $fail
