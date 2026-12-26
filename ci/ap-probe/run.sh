#!/usr/bin/env bash
# 켜져 있는 에뮬레이터(또는 adb 기기)에서 일반 앱이 숨김 AP를 켤 수 있는지 시험한다.
set -uo pipefail
cd "$(dirname "$0")"
PKG=app.hiddenlink.probe
adb root >/dev/null 2>&1; sleep 2; adb wait-for-device
SDK=$(adb shell getprop ro.build.version.sdk | tr -d '\r')
echo "device: sdk $SDK, $(adb shell getprop ro.build.fingerprint)"
echo "Wi-Fi 모듈: $(adb shell dumpsys package com.google.android.wifi com.android.wifi 2>/dev/null | grep -m1 -o 'versionCode=[0-9]*')"
adb install -r -g build/ap-probe.apk >/dev/null || exit 1
SUMMARY=()

try() { # wifi(on|off) route(system|public) band hidden
  adb shell am force-stop $PKG; adb shell svc wifi $([ "$1" = on ] && echo enable || echo disable)
  sleep 4; adb shell rm -f '/data/vendor/wifi/hostapd/hostapd*.conf'; adb logcat -c
  adb shell am start -W -n $PKG/.ProbeActivity --es route "$2" --ei band "$3" --ez hidden "$4" >/dev/null
  for _ in $(seq 20); do
    adb logcat -d -s HLPROBE:V | grep -q -E 'STARTED|FAILED|REFUSED|BLOCKED' && break; sleep 0.5
  done
  sleep 1
  local out ap
  out=$(adb logcat -d -s HLPROBE:V | grep -o -E '(STARTED hidden=[a-z]+|FAILED reason=[0-9]+|REFUSED .*|BLOCKED [^:]*)' | head -1)
  ap=$(adb shell 'cat /data/vendor/wifi/hostapd/hostapd*.conf 2>/dev/null' | grep -o -E '^(interface|ignore_broadcast_ssid|channel)=.*' | sort -u | tr '\r\n' '  ')
  SUMMARY+=("API $SDK | 기존 Wi-Fi $1 | $2 | 밴드 $3 | 숨김 $4 | $out | $ap| $(adb shell ip -4 -o addr show | awk '$2 ~ /wlan|ap|softap/ {print $2, $4}' | tr '\n' ' ')")
  echo "=== wifi=$1 route=$2 band=$3 hidden=$4 -> $out"
  adb logcat -d -v brief | grep -E '^./(WifiService|HalDevMgr|SoftAp|WifiActiveModeWarden|HostapdHal|WifiNative|ApConfigUtil|InterfaceConflict|WifiPermissions|WifiManager|LocalOnly)' | grep -v -E 'onApInstanceInfo|updateRtt' | cut -c1-330 | head -32
}
try off system 1 true
try on system 1 true
try off public 1 true
try off system 1 false

# 안드로이드 16부터는 테더링 API로 켠다. 먼저 일반 앱 그대로, 다음은 셸 권한을 빌린 뒤.
# 여기부터 adb는 루트가 아니다. 결과 파일을 읽을 때만 에뮬레이터의 su를 쓴다.
root() { adb shell "su 0 sh -c '$1'"; }
ap_conf() { root 'cat /data/vendor/wifi/hostapd/hostapd*.conf' 2>/dev/null | grep -o -E '^(interface|ignore_broadcast_ssid|channel|ssid2)=.*' | sort -u | tr '\r\n' '  '; }
attempt() { # 설명 route
  root 'rm -f /data/vendor/wifi/hostapd/hostapd*.conf'; adb logcat -c
  adb shell am start -W -f 0x10008000 -n $PKG/.ProbeActivity --es route "$2" >/dev/null
  for _ in $(seq 16); do
    adb logcat -d -s HLPROBE:V | grep -q -E 'STARTED|FAILED|REFUSED|BLOCKED|STOPPING' && break; sleep 0.5
  done
  sleep 2; note "$1 | $2"
  adb logcat -d -v brief | grep -E '^./(Tethering|WifiService|SoftAp|HLPROBE|AndroidRuntime)' | grep -v 'onApInstanceInfo' | cut -c1-260 | head -${LINES_MAX:-12}
}
note() {
  local out; out=$(adb logcat -d -s HLPROBE:V | grep -o -E '(STARTED .*|FAILED .*|REFUSED .*|BLOCKED .*|STOPPING)' | head -1 | cut -c1-150)
  SUMMARY+=("API $SDK | $1 | $out | $(ap_conf)| $(adb shell ip -4 -o addr show | awk '$2 ~ /wlan|ap|softap/ {print $2, $4}' | tr '\n' ' ')")
  echo "=== $1 -> $out"
}
borrow() { # 권한 [am 옵션]
  adb logcat -c; adb shell am instrument -w ${2:-} -e permission "$1" $PKG/.ShellGate >build/gate.txt 2>&1 &
  sleep 4; echo "--- $1 빌리기: 앱 pid $(adb shell pidof $PKG)"; head -5 build/gate.txt; adb logcat -d -s HLPROBE:V | grep GATE
}
if [ "$SDK" -ge 36 ]; then
  adb unroot >/dev/null 2>&1; sleep 2; adb wait-for-device
  adb shell am force-stop $PKG; adb shell svc wifi disable; sleep 2
  adb shell appops set $PKG WRITE_SETTINGS allow
  attempt '일반 앱, 시스템 설정 변경 허용' tether
  # 로컬 전용 핫스팟이 앱의 설정을 그대로 쓰는 조건은 NETWORK_SETTINGS 권한이다. 앱을 다시 띄우지 않고 빌린다.
  borrow NETWORK_SETTINGS --no-restart
  attempt '권한 빌림, Wi-Fi 꺼짐' system
  adb shell svc wifi enable; sleep 5
  attempt '권한 빌림, Wi-Fi 켜짐' system
  adb shell pkill -f com.android.commands.am.Am; sleep 1
  adb shell input keyevent HOME; sleep 6; note 'am 종료 + 홈 화면 | 켜 둔 채'
  attempt 'am 종료 뒤 다시 켜기' system
  # USB 디버깅을 끈 것처럼 adbd를 멈추고 그 사이에 켠다. adbd가 띄운 프로세스는 함께 죽으므로 되살릴 쪽은 cgroup을 옮긴다.
  root 'rm -f /data/vendor/wifi/hostapd/hostapd*.conf'; adb logcat -c
  adb shell am start -f 0x10008000 -n $PKG/.ProbeActivity --es route system --ei delay 6000 >/dev/null
  root 'setsid sh -c "echo \$\$ >/sys/fs/cgroup/cgroup.procs; sleep 1; stop adbd; log -t HLPROBE adbd=\$(getprop init.svc.adbd); sleep 9; log -t HLPROBE adbd=\$(getprop init.svc.adbd); start adbd" >/dev/null 2>&1 &'
  sleep 13; timeout 40 adb wait-for-device; adb logcat -d -v time -s HLPROBE:V | tail -8
  note 'adbd가 멈춘 동안 | system'
fi
echo; echo "=== 요약"; printf '%s\n' "${SUMMARY[@]}"
