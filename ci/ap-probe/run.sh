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

# 루트가 아닌 adb 셸(uid 2000)로 같은 일을 시켜 본다. 확인용 파일 읽기에만 에뮬레이터의 su를 쓴다.
adb unroot >/dev/null 2>&1; sleep 2; adb wait-for-device
APK=$(adb shell pm path $PKG | tr -d '\r' | sed 's/^package://')
adb shell am force-stop $PKG; adb shell svc wifi disable
shell_try() { # lohs|tether band
  sleep 3; adb shell "su 0 sh -c 'rm -f /data/vendor/wifi/hostapd/hostapd*.conf'"; adb logcat -c
  adb shell "CLASSPATH=$APK app_process / $PKG.ShellHelper $1 $2" >build/shell.txt 2>&1 &
  local job=$! out ap
  sleep 6
  ap=$(adb shell "su 0 sh -c 'cat /data/vendor/wifi/hostapd/hostapd*.conf'" 2>/dev/null | grep -o -E '^(interface|ignore_broadcast_ssid|channel|ssid2)=.*' | sort -u | tr '\r\n' '  ')
  out=$(grep -E '^(STARTED|FAILED|REFUSED|TETHER|Exception)' build/shell.txt | tr -d '\r' | head -2 | tr '\n' ';')
  SUMMARY+=("API $SDK | adb 셸 $(grep -o 'uid=[0-9]*' build/shell.txt | head -1) | $1 | 밴드 $2 | 숨김 true | $out | $ap| $(adb shell ip -4 -o addr show | awk '$2 ~ /wlan|ap|softap/ {print $2, $4}' | tr '\n' ' ')")
  echo "=== shell $1 band=$2 -> $out"; head -30 build/shell.txt | cut -c1-300
  adb logcat -d -v brief | grep -E '^./(WifiService|SoftAp|WifiActiveModeWarden|Tethering|WifiPermissions)' | grep -E 'ssid|Hidden|lohs|LOHS|softap|SoftAp|denied|reject|rror' | cut -c1-260 | head -14
  wait $job
}
shell_try lohs 1
shell_try tether 1
echo; echo "=== 요약"; printf '%s\n' "${SUMMARY[@]}"
