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
expect /tmp/1.log '한꺼번에: 받기 [0-9]+.* \+ [0-9]+.*보내기 [0-9]+.* \+ [0-9]+' 'both links at once: measured'
for t in TETHER AWARE; do
  timeout 90 adb shell am instrument -r -w -e test $t $P/.LabRunner >/tmp/$t.log 2>&1; grep -a 'stream=' /tmp/$t.log | sed 's/.*stream=//'
  expect /tmp/$t.log '안 됨: |쓸 수 없음' "$t ends with a reason"
done

# A virtual AirDrop link: a cable to a network of its own, in which a fake iPhone answers. Android does not know this
# interface, so at first no app may send over it. Then it gets a rule for the shell alone, and last one for everybody.
adb root; sleep 3; adb wait-for-device
(cd fakephone && CGO_ENABLED=0 go build -o /tmp/fakephone .) && adb push /tmp/fakephone /data/local/tmp/ >/dev/null
adb shell 'chmod 755 /data/local/tmp/fakephone; setsid unshare -n /data/local/tmp/fakephone awdl0 >/data/local/tmp/phone.log 2>&1 </dev/null &'
sleep 1; pid=$(adb shell pidof fakephone | tr -d '\r'); echo "fake iPhone $pid"
link_up() { adb shell "ip link add wondertap0 type veth peer name awdl0 netns $pid; nsenter -t $pid -n ip link set awdl0 up; ip link set wondertap0 up; $1"; }
link_down() { adb shell "ip link del wondertap0; ip -6 rule del pref 14000 2>/dev/null"; sleep 4; }
rule='ip -6 route add fe80::/64 dev wondertap0 table 1077; ip -6 rule add from all oif wondertap0 lookup 1077 pref 14000'
timeout 330 adb shell su shell am instrument -r -w -e test AIRDROP $P/.LabRunner >/tmp/air.log 2>&1 & test=$!
sleep 24; adb exec-out screencap -p >/tmp/share.png; echo '@@SHOT share.png'; base64 -w 3000 /tmp/share.png; echo '@@END'
read_file() { start=$(date +%s); got=$(adb shell "content read --uri content://$P.file/test 2>/dev/null | head -c 2097152 | wc -c" | tr -d '\r'); took=$(($(date +%s) - start)); echo "$1 file: $got bytes in $took s"; }
read_file slow; slow=$took
sleep 28; read_file hurried  # half a minute after the first read without an answer from an iPhone
[ "$slow" -ge 6 ] && [ "$took" -le 4 ] && echo 'PASS the file is slow at first and fast when that does not help' || { echo 'FAIL the speed of the file'; fail=1; }
link_up true; sleep 35; link_down
link_up "$rule uidrange 2000-2000"; sleep 25; link_down
link_up "$rule"
wait $test; grep -a 'stream=' /tmp/air.log | sed 's/.*stream=//'; echo '--- fake iPhone'; adb shell cat /data/local/tmp/phone.log
grep -a 'stream=' /tmp/air.log | awk '/새 통로/ { part++ } { print > ("/tmp/air" (part + 0) ".log") }'
expect /tmp/air0.log '공유 창을 띄움' 'the share window opens after a quiet time'
expect /tmp/air1.log '보낼 길: 없음, ENETUNREACH' 'closed link: sees that there is no way'
expect /tmp/air1.log '이름에 답함: \[_hiddenlink' 'closed link: the iPhone answers all the same'
expect /tmp/air1.log '7898에 연결: ENETUNREACH' 'closed link: cannot connect'
expect /tmp/air1.log '셸이 1번 기기의 7899에 연결: nc:connect:Networkisunreachable' 'closed link: the shell cannot connect either'
expect /tmp/air1.log '5Mbit/s로 쏟은 UDP: 1250KB 가운데 1[12][0-9][0-9]KB가 닿음' 'closed link: datagrams arrive'
expect /tmp/air2.log '7898에 연결: ENETUNREACH' 'link for the shell alone: the app cannot connect'
expect /tmp/air2.log '셸이 1번 기기의 7899에 연결: 이어짐' 'link for the shell alone: the shell connects'
expect /tmp/air3.log '보낼 길: 있음' 'open link: sees the way'
expect /tmp/air3.log '^.*왕복 .*받기 [0-9]+.*보내기 [0-9]+' 'open link: measured'
expect /tmp/air3.log '아이폰 → 탭 연결: 왕복 .*받기 [0-9]+.*보내기 [0-9]+' 'open link: the other direction measured'
expect /tmp/air.log '파일 보내기를 멈춤' 'the slow file ends'
adb unroot; sleep 3; adb wait-for-device
adb shell am start -W -n $P/.LabActivity | tail -3; sleep 3
adb exec-out screencap -p >/tmp/lab.png; echo '@@SHOT lab.png'; base64 -w 3000 /tmp/lab.png; echo '@@END'
adb logcat -d | grep -E 'FATAL|AndroidRuntime' | grep -A8 "$P" | head -20
exit $fail
