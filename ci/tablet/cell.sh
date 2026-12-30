#!/usr/bin/env bash
# 데이터와 Wi-Fi를 껐다 켜기를 되풀이하며, 셀룰러 인터페이스가 시스템의 네트워크 목록에 없는 채로 켜져 있는 때가 있는지 본다.
set -u
adb wait-for-device; adb logcat -G 16M; adb logcat -b radio -G 8M
adb shell su 0 ip -ts monitor link >monitor.txt 2>&1 &
default() { adb shell dumpsys connectivity | sed -n 's/^Active default network: *//p' | tr -d '\r' | head -1; }
online() { [ "$(default)" != none ]; }; offline() { ! online; }
on_wifi() { adb shell cmd wifi status | grep 'Wifi is connected to' >/dev/null; }
wait_for() { for _ in $(seq "$1"); do "${@:2}" && return; sleep 1; done; return 1; }
up() { adb shell ip -4 -o addr show up | tr -d '\r' | awk '$2 != "lo" {print $2}' | sort | tr '\n' ' '; }
agents() { adb shell dumpsys connectivity | grep -o 'NetworkAgentInfo{.*' | cut -c1-330; }
N=0; LEFT=0
look() { # <때>: 네트워크가 하나도 없는데 켜져 있는 인터페이스
  local seen; seen=$(up); case "$seen" in *eth0*) ;; *) return ;; esac
  agents | grep eth0 >/dev/null && return
  LEFT=$((LEFT + 1)); echo "남아 있음 ($1, 되풀이 $N, $SECONDS초): $seen"; adb shell ip link show eth0; agents
  [ $LEFT -gt 3 ] || { adb logcat -b radio -d -v time | tail -60 | cut -c1-220; tail -20 monitor.txt | cut -c1-160; }
  for _ in 1 2 3 4 5 6; do sleep 5; echo "  $(up)"; done
}
END=$((SECONDS + ${1:-1500}))
while [ $SECONDS -lt $END ]; do
  N=$((N + 1)); adb shell svc wifi disable; adb shell svc data enable; wait_for 40 online || echo "인터넷이 돌아오지 않음 ($N)"
  sleep $((RANDOM % 6)); adb shell svc data disable; wait_for 15 offline || echo "꺼지지 않음 ($N): $(default)"
  look '데이터를 끈 바로 뒤'; sleep 3; look '데이터를 끄고 3초 뒤'
  if [ $((N % 2)) = 0 ]; then
    adb shell svc wifi enable; wait_for 30 on_wifi || echo "Wi-Fi가 돌아오지 않음 ($N)"; look 'Wi-Fi에 붙은 뒤'
    adb shell svc wifi disable; sleep 3; look 'Wi-Fi를 끊은 뒤'
  fi
done
echo "되풀이 $N, 남아 있던 차례 $LEFT"; echo '[셀룰러 인터페이스]'; grep -c ' eth0' monitor.txt; grep ' eth0' monitor.txt | cut -c1-140 | tail -12
