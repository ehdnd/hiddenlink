#!/usr/bin/env bash
# 임시: 갓 설치한 앱에 준 VPN 허락이 사라지는지 본다.
set -uo pipefail
APK=$1; OTHER=app.hiddenlink.othervpn; good=0; bad=0
op() { adb shell appops get $OTHER ACTIVATE_VPN | tr -d '\r' | tr '\n' ' '; }
answer() { adb logcat -d -v time -s OtherVpn | grep -E '자리를 가져옴|허락받지 못함' | tail -1; }
round() { # <번호> <지운 뒤 쉬는 초> <허락을 언제>
  local first later line start; adb logcat -c; start=$(date +%s.%N)
  adb install "$APK" >/dev/null; [ "$3" = 0 ] || sleep "$3"
  adb shell appops set $OTHER ACTIVATE_VPN allow; adb shell svc wifi disable; first=$(op)
  adb shell am start -n $OTHER/.Screen | grep -iE 'error|warn'
  line=; for _ in $(seq 40); do line=$(answer); [ "$line" ] && break; sleep 0.25; done
  later=$(op)
  if [[ $line == *'자리를 가져옴'* ]]; then good=$((good + 1)); else bad=$((bad + 1)); fi
  echo "회 $1 쉼 $2 늦춤 $3 | 바로: $first | 앱: ${line:-아무 기록 없음} | 뒤: $later"
  if [[ $line != *'자리를 가져옴'* ]]; then
    adb logcat -d -v time | grep -iE 'othervpn|appops|Vpn|PackageManager|START u0|permission' | tail -50 | cut -c1-240
    adb shell am start -n $OTHER/.Screen; sleep 3; echo "다시 열면: $(answer)"; adb shell appops set $OTHER ACTIVATE_VPN allow
    adb shell am start -n $OTHER/.Screen; sleep 3; echo "다시 허락하고 열면: $(answer)"
  fi
  adb uninstall $OTHER >/dev/null; sleep "$2"
}
round 1 5 0
for n in $(seq 2 60); do case $((n % 4)) in 0) round "$n" 0 0 ;; 1) round "$n" 2 0 ;; 2) round "$n" 6 0 ;; 3) round "$n" 2 1 ;; esac; done
echo "됨 $good, 안 됨 $bad"
