#!/usr/bin/env bash
# Runs the experiment app on the emulator against a fake iPhone at the other end of a virtual AirDrop link.
set -uo pipefail
cd "$(dirname "$0")"; P=app.hiddenlink.lab; fail=0; HOLD=40
pass() { echo "PASS $1"; }
bad() { echo "FAIL $1"; fail=1; }
expect() { if grep -aqE "$2" "$1"; then pass "$3"; else bad "$3"; fi; }
shot() { adb exec-out screencap -p >/tmp/$1.png; echo "@@SHOT $1.png"; base64 -w 3000 /tmp/$1.png; echo '@@END'; }
in_front() { for _ in $(seq $(($2 * 2))); do adb shell dumpsys window | grep -a mCurrentFocus | tail -1 | grep -qiE "$1" && return 0; sleep 0.5; done; return 1; }
SHARE='chooser|resolver'
(cd fakephone && CGO_ENABLED=0 go build -o /tmp/fakephone .)
for i in $(seq 40); do load=$(adb shell cat /proc/loadavg | cut -d. -f1); [ "$load" -lt 3 ] && break; sleep 5; done; echo "load $load after $((i * 5)) s"
adb root; sleep 3; adb wait-for-device; adb install -r out/hiddenlink-lab.apk
adb push /tmp/fakephone /data/local/tmp/ >/dev/null; adb shell chmod 755 /data/local/tmp/fakephone; adb logcat -c

# The link is a cable to a network of its own. Like Android does with the real one, it lets the app answer whoever comes
# in, but gives it no way to speak first: only sockets that carry the mark of an arriving connection find the route.
phone() { adb shell pkill fakephone; adb shell "setsid unshare -n /data/local/tmp/fakephone $1 awdl0 >/data/local/tmp/phone.log 2>&1 </dev/null &"; sleep 1; pid=$(adb shell pidof fakephone | tr -d '\r'); echo "fake iPhone $pid, $1"; }
adb shell 'sysctl net.ipv4.tcp_fwmark_accept; ip6tables -w -t mangle -A INPUT -i wondertap0 -j MARK --set-xmark 0x30999/0xffefffff; ip -6 rule add fwmark 0x10999/0x1ffff lookup 1077 pref 14000'
link_up() { adb shell "ip link add wondertap0 type veth peer name awdl0 netns $pid; nsenter -t $pid -n ip link set awdl0 up; ip link set wondertap0 up; ip -6 route add fe80::/64 dev wondertap0 table 1077"; }
link_down() { adb shell ip link del wondertap0; }

echo '=== ① as the person runs it, with an iPhone that is slow towards the tablet and may not send to everybody'
record() { adb shell cat /data/data/$P/files/report2.txt >/tmp/1.log 2>/dev/null; }
until_said() { for _ in $(seq "$2"); do record; [ "$(grep -acE "$1" /tmp/1.log)" -ge "${3:-1}" ] && return; sleep 1; done; bad "not said within $2 s: $1"; }
phone '-slow 19ms'
adb shell am start -W -n $P/.LabActivity --ei hold $HOLD | grep -E 'Error|Status'; sleep 2; shot page
python3 ui.py tap '^① ' 10; sleep 1; shot steps; python3 ui.py tap '^시작$' 10
in_front "$SHARE" 20 && pass 'the share window opens' || bad 'the share window did not open'
sleep 1; adb shell input keyevent BACK; in_front "$P/" 5 && pass 'the person closes it by mistake' || bad 'the share window did not close'
in_front "$SHARE" 25 && pass 'it opens again' || bad 'the share window did not open again'
sleep 1; shot share; link_up; sleep 5; adb shell ip -6 addr show dev wondertap0 | grep -c fe80
until_said '이대로 기다려 주세요|돌아와 주세요' 200; sleep 1; shot back; sleep $((HOLD - 13)); link_down
until_said 'Quick Share를 한 번 더 누르고' 60
in_front "$SHARE" 10 && pass 'without a link the share window opens once more' || bad 'the share window did not open once more'
link_up; until_said '옆 버튼을 눌러 화면을 꺼' 60; sleep 6; link_down; sleep 8; link_up
until_said '아이폰의 화면을 켜고' 120; until_said '▶ ①이 끝났습니다|하지 못했습니다' 90; sleep 2; shot done; cat /tmp/1.log; echo '--- fake iPhone'; adb shell cat /data/local/tmp/phone.log
expect /tmp/1.log '새 통로 wondertap0' 'sees the link'
expect /tmp/1.log '아이폰이 들어옴: wondertap0, 앱 fake' 'the iPhone enters'
expect /tmp/1.log '왕복 [0-9.]+( [0-9.]+){29}ms' 'thirty round trips'
expect /tmp/1.log '쉬었다가 왕복 [0-9.]+( [0-9.]+){9}ms' 'ten round trips with rests'
expect /tmp/1.log '탭에게만 socket, 100바이트 60개: 60개 닿음, .*하나에 1[01]\..*, 간격( [0-9.]+){59}(,|$)' 'a small datagram takes 10 ms, and every gap is written down'
expect /tmp/1.log '탭에게만, 1200바이트 60개: 60개 닿음, .*하나에 (1[89]|19)\.' 'a large datagram takes 19 ms'
expect /tmp/1.log '탭에게만, 통화, 1200바이트 60개: 60개 닿음, .*하나에 9\.' 'the better class is seen'
expect /tmp/1.log '모두에게 ff02::1 socket, .*아이폰이 0개만 보냄\(65 No route to host\)' 'the iPhone says that it may not send to everybody'
[ "$(grep -c '^.*모두에게 .*개만 보냄' /tmp/1.log)" = 9 ] && pass 'all nine ways to everybody were tried' || bad 'not all nine ways to everybody were tried'
expect /tmp/1.log '연결 하나로 받기: [4-6][0-9][0-9]kbit/s' 'one connection is slow'
expect /tmp/1.log '연결 하나로 받기\(통화\): ' 'the better class is used for a connection too'
expect /tmp/1.log '연결 네 개로 함께 받기: [0-9]+[kM]bit/s' 'four connections'
expect /tmp/1.log '보내면서 탭에게만, 1200바이트 60개: 60개 닿음' 'both ways at once'
expect /tmp/1.log '그동안 탭 → 아이폰: [0-9]+Mbit/s' 'the fast direction'
expect /tmp/1.log '아이폰의 awdl0\(한 번에 1450바이트\)가 센 것: ' "the iPhone's counters"
expect /tmp/1.log '앱이 스스로 공유 창을 치움' 'the app closes the share window itself'
expect /tmp/1.log '초째: 왕복 [0-9]+ms.*탭에게만 .*연결로 ' 'measures again in between'
expect /tmp/1.log "공유 창을 닫은 뒤 ${HOLD}초 동안: [0-9]+번 물어 [0-9]+번 답함, .*통로는 사라짐" 'watches the link without the window'
expect /tmp/1.log '사라진 통로 wondertap0' 'sees that the link is gone'
[ "$(grep -c '아이폰이 들어옴' /tmp/1.log)" -ge 3 ] && pass 'the iPhone comes back' || bad 'the iPhone did not come back'
expect /tmp/1.log "아이폰 화면을 끄라고 한 뒤 ${HOLD}초 동안: .*통로는 아직 있음, .*쉬었다가 왕복 [0-9.]+ms" 'watches the link with the screen off'
expect /tmp/1.log '아이폰 화면을 다시 켜라고 한 뒤 30초 동안: ' 'watches the link after the iPhone is woken'
expect /tmp/1.log '▶ ①이 끝났습니다' 'comes to the end'
in_front "$P/" 5 && pass 'ends with its own page in front' || bad 'its page is not in front at the end'
grep -q 'text="② ' <<<"$(adb exec-out uiautomator dump --compressed /dev/tty)" && pass 'the next button is on the screen' || bad 'the next button is not on the screen'
link_down; sleep 3

echo '=== ② with an iPhone that may send to everybody, hangs up once, and sends a file'
phone '-slow 1ms -everyone -lost 50 -drop'
said() { for _ in $(seq "$2"); do grep -aqE "$1" /tmp/2.raw && return; sleep 1; done; bad "not said within $2 s: $1"; }
timeout 600 adb shell am instrument -r -w -e test RECEIVING -e hold $HOLD $P/.LabRunner >/tmp/2.raw 2>&1 & test=$!
sleep 8; link_up; said '이제 아이폰의 AirDrop 창에서' 240; sleep 3; adb shell kill -USR1 "$pid"
said 'AirDrop 창을 닫아 주세요' 120; sleep 4; grep -aq '창이 닫힘' /tmp/2.raw && bad 'did not wait for the AirDrop window to close'; adb shell kill -USR2 "$pid"
wait $test; grep -a 'stream=' /tmp/2.raw | sed 's/.*stream=//' | tee /tmp/2.log; echo '--- fake iPhone'; adb shell cat /data/local/tmp/phone.log
expect /tmp/2.log '탭에게만, 1200바이트 2000개: [0-9]+개 닿음, .*, 간격 ~' 'a fast link is measured with more'
expect /tmp/2.log '모두에게 ff02::1 socket, 1200바이트 60개: 5[89]개 닿음' 'some of what went to everybody is lost'
expect /tmp/2.log '모두에게 많이, 보통, 1200바이트 2000개: 19[0-9][0-9]개 닿음, .*[3-4][0-9]Mbit/s' 'to everybody is fast'
expect /tmp/2.log '1200바이트 60개: 58개 닿음, .*, 닿은 것은 1: 101{49}01{8}(,|$)' 'says which ones were lost'
expect /tmp/2.log '재다 끊김: 아이폰이 연결을 닫음' 'notices that the iPhone hung up'
expect /tmp/2.log '탭 → 아이폰: [0-9]+Mbit/s' 'goes on with the next step after that'
expect /tmp/2.log '보내면서 모두에게, 1200바이트 500개: ' 'to everybody while the tablet sends'
[ "$(grep -c '초씩 쉬었다가 왕복 [0-9.]* ' /tmp/2.log)" = 1 ] && pass 'does not start all over' || bad 'started all over'
expect /tmp/2.log '파일의 앞부분: [0-9.]+MB, [0-9]+초, 평균 [12][0-9]Mbit/s' 'the beginning of the file is measured'
expect /tmp/2.log '파일이 들어오는 동안 이 앱은: 왕복 .*모두에게 .*연결로 ' 'measures its own link while the file comes in'
expect /tmp/2.log '통로로 들어온 파일: [12][0-9]\.[0-9]MB, [0-9]+초, 평균 [12][0-9]Mbit/s$' 'the file is measured'
expect /tmp/2.log '파일이 끝난 뒤 이 앱은: 왕복 .*모두에게 ' 'measures again after the file'
expect /tmp/2.log '아이폰의 AirDrop 창이 닫힘' 'waits until the AirDrop window is closed'
expect /tmp/2.log "창을 닫은 뒤 ${HOLD}초 동안: [0-9]+번 물어 [0-9]+번 답함" 'watches the link after the file'
expect /tmp/2.log "화면을 끄라고 한 뒤 ${HOLD}초 동안: " 'then with the screen off'
expect /tmp/2.log '▶ ②까지 끝났습니다' 'comes to the end of ②'
link_down

echo '=== what stands in the way is said at once, and the record outlives the app'
page() { adb shell am force-stop $P; adb shell am start -W -n $P/.LabActivity | grep -E 'Error|Status'; sleep 2; }
adb shell svc wifi disable; sleep 3; alive=0
for n in 1 2 3; do
  page; python3 ui.py tap '^① ' 10; sleep 1; python3 ui.py tap '^시작$' 10; sleep 3; adb shell pidof $P >/dev/null && alive=$((alive + 1))
done
[ $alive = 3 ] && pass 'the app outlives a test that ends at once' || bad "the app outlived a test that ends at once $alive times of 3"
shot refused; page; record; n=$(grep -ac '▶ 끝까지 하지 못했습니다: .*켜 주세요' /tmp/1.log)
[ "$n" = 3 ] && pass 'the record outlives the app' || bad "the record holds $n of 3 tests"
python3 ui.py find '①이 끝났습니다' 10 >/dev/null && pass 'the old record is on the page' || bad 'the old record is not on the page'
adb logcat -d -b crash | grep -A 20 "Process: $P" >/tmp/crash.txt; [ -s /tmp/crash.txt ] && { bad 'the app crashed'; cat /tmp/crash.txt; }
exit $fail
