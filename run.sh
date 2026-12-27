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
for role in peripheral central; do
  other=central; [ $role = central ] && other=peripheral
  echo "=== tablet $role, iPhone $other"
  adb logcat -c
  if [ $role = peripheral ]; then
    timeout 150 adb shell am instrument -r -w -e role $role $P/.Probe >/tmp/app.log 2>&1 & app=$!
    sleep 4; timeout 140 /tmp/bv/bin/python peer.py android-netsim $other 2>&1 | cut -c1-300 | tail -40
  else
    timeout 140 /tmp/bv/bin/python peer.py android-netsim $other >/tmp/peer.log 2>&1 & peer=$!
    sleep 4; timeout 150 adb shell am instrument -r -w -e role $role $P/.Probe >/tmp/app.log 2>&1 & app=$!
    wait $peer; cut -c1-300 /tmp/peer.log | tail -40
  fi
  wait $app; grep -a 'stream=' /tmp/app.log | sed 's/.*stream=/tablet: /' ; grep -aA12 'result ' /tmp/app.log | head -20
  grep -aq 'result ok' /tmp/app.log || { fail=1; adb logcat -d | grep -iE 'bleprobe|bt_|bluetooth' | tail -60 | cut -c1-220; }
done
exit $fail
