#!/usr/bin/env bash
# 켜져 있는 에뮬레이터(또는 adb 기기)에서 숨김 AP를 시험하고 결과를 요약한다.
set -uo pipefail
cd "$(dirname "$0")"
PKG=app.hiddenlink.probe
adb root >/dev/null 2>&1; sleep 2; adb wait-for-device
echo "device: sdk $(adb shell getprop ro.build.version.sdk), $(adb shell getprop ro.build.fingerprint)"
echo "hidden api policy: $(adb shell settings get global hidden_api_policy)"
adb install -r -g build/ap-probe.apk >/dev/null || exit 1

try() { # route band hidden
  adb logcat -c
  adb shell am force-stop $PKG; sleep 1
  adb shell am start -W -n $PKG/.ProbeActivity --es route "$1" --ei band "$2" --ez hidden "$3" >/dev/null
  for _ in $(seq 20); do
    adb logcat -d -s HLPROBE:V | grep -q -E 'STARTED|FAILED|REFUSED|BLOCKED' && break; sleep 1
  done
  sleep 1
  echo "=== route=$1 band=$2 hidden=$3"
  adb logcat -d -s HLPROBE:V | grep HLPROBE | sed -E 's/^.*HLPROBE *: //' | grep -v '^\s*at ' | cut -c1-420
  echo "--- hostapd"
  adb shell 'cat /data/vendor/wifi/hostapd/hostapd*.conf 2>/dev/null' | grep -E '^(interface|ssid2|ignore_broadcast_ssid|channel|hw_mode|wpa)=' | sort -u
  adb shell ip -4 -o addr | awk '{print $2, $4}' | grep -E 'ap|wlan|softap|br' || true
}
try system 1 true
try system 2 true
try public 1 true
echo "=== shell start-lohs (기준선)"; adb shell am force-stop $PKG; sleep 2
adb shell cmd wifi start-lohs hl-shell wpa2 probe-pass-1234 2>&1 | head -5
sleep 3; adb shell ip -4 -o addr | awk '{print $2, $4}'
echo "=== 관련 로그"
adb logcat -d | grep -i -E 'softap|hostapd|LocalOnly|lohs|HalDevMgr' | tail -40 | cut -c1-260
