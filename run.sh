#!/usr/bin/env bash
# Runs the experiment app on the emulator against a fake iPhone on the emulator's virtual Bluetooth.
set -uo pipefail
cd "$(dirname "$0")"; P=app.hiddenlink.lab
python3 -m venv /tmp/bv && /tmp/bv/bin/pip install -q 'bumble[android]' 2>&1 | tail -2
adb shell cmd bluetooth_manager enable
for i in $(seq 40); do load=$(adb shell cat /proc/loadavg | cut -d. -f1); [ "$load" -lt 3 ] && break; sleep 5; done; echo "load $load after $((i * 5)) s"
adb install -r out/hiddenlink-lab.apk
for p in BLUETOOTH_ADVERTISE BLUETOOTH_CONNECT BLUETOOTH_SCAN NEARBY_WIFI_DEVICES; do adb shell pm grant $P android.permission.$p; done
fail=0
expect() { if grep -aqE "$2" "$1"; then echo "PASS $3"; else echo "FAIL $3"; fail=1; fi; }
adb logcat -c
/tmp/bv/bin/python phone.py android-netsim >/tmp/phone.log 2>&1 & phone=$!
timeout 400 adb shell am instrument -r -w -e test BLUETOOTH $P/.LabRunner >/tmp/1.log 2>&1
grep -a 'stream=' /tmp/1.log | sed 's/.*stream=//'
echo '--- fake iPhone'; grep -a ' phone: ' /tmp/phone.log | tail -30; grep -av ' phone: ' /tmp/phone.log | sort | uniq -c | sort -rn | head -8
kill $phone
for name in '블루투스 1' '블루투스 2'; do
  sed -n "/$name/,/블루투스 2\|끝/p" /tmp/1.log >/tmp/part.log
  [ "$name" = '블루투스 2' ] && sed -n '/블루투스 2/,$p' /tmp/1.log >/tmp/part.log
  expect /tmp/part.log '처음 그대로: 왕복 .*받기 [0-9]+.*보내기 [0-9]+' "$name: measured as it is"
  expect /tmp/part.log '긴 패킷과 2M: 왕복 .*받기 [0-9]+.*보내기 [0-9]+' "$name: measured with long packets"
  expect /tmp/part.log '빠른 간격: 왕복 .*받기 [0-9]+.*보내기 [0-9]+' "$name: measured with a short interval"
done
for t in TETHER AWARE; do
  timeout 90 adb shell am instrument -r -w -e test $t $P/.LabRunner >/tmp/$t.log 2>&1; grep -a 'stream=' /tmp/$t.log | sed 's/.*stream=//'
  expect /tmp/$t.log '안 됨: ' "$t ends with a reason"
done
adb shell am start -W -n $P/.LabActivity | tail -3; sleep 3
adb exec-out screencap -p >/tmp/lab.png; echo '@@SHOT lab.png'; base64 -w 3000 /tmp/lab.png; echo '@@END'
adb logcat -d | grep -E 'FATAL|AndroidRuntime' | grep -A8 "$P" | head -20
exit $fail
