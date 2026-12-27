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
# interface, so at first no app may send over it; the second time it gets a rule that lets everybody through.
adb root; sleep 3; adb wait-for-device
(cd fakephone && CGO_ENABLED=0 go build -o /tmp/fakephone .) && adb push /tmp/fakephone /data/local/tmp/ >/dev/null
adb shell 'chmod 755 /data/local/tmp/fakephone; setsid unshare -n /data/local/tmp/fakephone awdl0 >/data/local/tmp/phone.log 2>&1 </dev/null &'
sleep 1; pid=$(adb shell pidof fakephone | tr -d '\r'); echo "fake iPhone $pid"
link_up() { adb shell "ip link add wondertap0 type veth peer name awdl0 netns $pid; nsenter -t $pid -n ip link set awdl0 up; ip link set wondertap0 up; $1"; }
timeout 330 adb shell su shell am instrument -r -w -e test AIRDROP $P/.LabRunner >/tmp/air.log 2>&1 & test=$!
sleep 15; adb exec-out screencap -p >/tmp/share.png; echo '@@SHOT share.png'; base64 -w 3000 /tmp/share.png; echo '@@END'
start=$(date +%s); got=$(adb shell "content read --uri content://$P.file/test | head -c 1048576 | wc -c" | tr -d '\r'); echo "slow file: $got bytes in $(($(date +%s) - start)) s"
link_up true; sleep 45
adb shell ip link del wondertap0; sleep 5
link_up 'ip -6 route add fe80::/64 dev wondertap0 table 1077; ip -6 rule add from all oif wondertap0 lookup 1077 pref 14000'
wait $test; grep -a 'stream=' /tmp/air.log | sed 's/.*stream=//'; echo '--- fake iPhone'; adb shell cat /data/local/tmp/phone.log
grep -a 'stream=' /tmp/air.log | sed '/사라진 통로/,$d' >/tmp/air1.log; grep -a 'stream=' /tmp/air.log | sed '1,/사라진 통로/d' >/tmp/air2.log
expect /tmp/air1.log '보낼 길: 없음, ENETUNREACH' 'closed link: sees that there is no way'
expect /tmp/air1.log '이름에 답함: \[_hiddenlink' 'closed link: the iPhone answers all the same'
expect /tmp/air1.log '7898에 연결: ENETUNREACH' 'closed link: cannot connect'
expect /tmp/air1.log 'UDP가 들어오기 시작함' 'closed link: datagrams arrive'
expect /tmp/air2.log '보낼 길: 있음' 'open link: sees the way'
expect /tmp/air2.log '셸이 1번 기기의 7899에 연결: 이어짐' 'open link: the shell connects'
expect /tmp/air2.log '왕복 .*받기 [0-9]+.*보내기 [0-9]+' 'open link: measured'
expect /tmp/air2.log '아이폰 → 탭 연결: 왕복 .*받기 [0-9]+.*보내기 [0-9]+' 'open link: the other direction measured'
expect /tmp/air2.log '파일 보내기를 멈춤' 'the slow file ends'
adb unroot; sleep 3; adb wait-for-device
adb shell am start -W -n $P/.LabActivity | tail -3; sleep 3
adb exec-out screencap -p >/tmp/lab.png; echo '@@SHOT lab.png'; base64 -w 3000 /tmp/lab.png; echo '@@END'
adb logcat -d | grep -E 'FATAL|AndroidRuntime' | grep -A8 "$P" | head -20
exit $fail
