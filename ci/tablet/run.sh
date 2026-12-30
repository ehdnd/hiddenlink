#!/usr/bin/env bash
# 임시: 켠 뒤로 잠금을 한 번도 풀지 않은 탭에서 am instrument가 어디서, 언제까지 기다리는지 본다
set -uo pipefail
APK=$1 SHOTS=$2; mkdir -p "$SHOTS"; cd "$(dirname "$0")" || exit 1
PKG=app.hiddenlink.tab
ROOT=; adb shell su 0 id 2>/dev/null | grep 'uid=0' >/dev/null && ROOT=1
now() { date -u +%H:%M:%S; }
wait_for() { for _ in $(seq "$1"); do "${@:2}" && return; sleep 1; done; return 1; }
booted() { [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; }
user() { adb shell am get-started-user-state 0 | tr -d '\r'; }
app_pid() { adb shell pidof $PKG | tr -d '\r'; }
state() {
  echo "$(now) user=$(user) pid=$(app_pid) instr=$(adb shell dumpsys activity processes | grep -c "mInstr=.*$PKG") permission=$(adb shell dumpsys activity processes | grep -c "mUiAutomationConnection") log=$(adb logcat -d -v time -s HiddenLink | grep -v -e '^---' | tail -1 | cut -c1-110)"
}
where() { # 앱과 am 명령이 지금 무엇을 기다리는가
  adb shell ps -A -o PID,PPID,USER,S,WCHAN:28,ETIME,ARGS | grep -E 'hiddenlink|commands\.am|PID' | cut -c1-200
  adb shell dumpsys activity processes $PKG | grep -E "ProcessRecord|mInstr|pid=|thread=|starting|pending|ActiveInstrumentation|nlock" | head -30 | cut -c1-220
  local pid; pid=$(app_pid)
  if [ "$ROOT" ] && [ "$pid" ]; then
    adb shell su 0 debuggerd -j "$pid" | grep -v '^$' | grep -A 22 -E '^"(main|Instr|Binder|UiAuto)' | head -140
    local am; am=$(adb shell pgrep -f commands.am.Am | tr -d '\r' | head -1)
    [ "$am" ] && adb shell su 0 debuggerd -j "$am" | grep -v '^$' | grep -A 18 -E '^"(main|Binder)' | head -60
  fi
}
trial() { # <이름> <명령 전에 기다릴 초> <명령 뒤에 지켜볼 초> <PIN이 있는가>
  echo "--- $1"; adb reboot; sleep 5; timeout 180 adb wait-for-device; wait_for 180 booted; echo "$(now) booted, user=$(user)"
  sleep "$2"; echo "$(now) command, user=$(user)"
  { date -u +%H:%M:%S; adb shell am instrument -w $PKG/.SystemPermission; echo "exit $?"; date -u +%H:%M:%S; } >"$SHOTS/am-$1.txt" 2>&1 &
  local end=$((SECONDS + $3)) i=0
  while [ $SECONDS -lt $end ]; do state; i=$((i + 1)); [ $i = 3 ] && where; sleep 3; done
  where
  if [ "$4" ]; then
    echo "$(now) unlock"; adb shell wm dismiss-keyguard; sleep 2; adb shell input text 1234; adb shell input keyevent 66
    for _ in 1 2 3 4 5 6 7 8; do state; sleep 2; done
  fi
  echo "am wrote:"; cat "$SHOTS/am-$1.txt"
  echo "log:"; adb logcat -b main,system,events,crash -d -v time | grep -E "$PKG|HiddenLink|Instrument|am_uid_|UiAutomation|user_unlock|nlocked user|USER_UNLOCKED|BOOT_COMPLETED|adbd" | grep -v -E 'uiautomator|chatty' | cut -c1-260 | tail -120
  echo "crash:"; adb shell dumpsys dropbox --print data_app_crash | grep -A 14 "Process: $PKG" | head -60
}
adb install "$APK"; adb shell pm grant $PKG android.permission.POST_NOTIFICATIONS
adb shell am start -W -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -n $PKG/.MainActivity; sleep 3
trial no-pin 0 30 ''
adb shell locksettings set-pin 1234; sleep 2
trial locked-soon 0 60 1
trial locked-later 60 60 1
