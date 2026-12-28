#!/usr/bin/env bash
set -uo pipefail
APK=$1 SHOTS=$2; mkdir -p "$SHOTS"; cd "$(dirname "$0")" || exit 1
PKG=app.hiddenlink.tab; UI="python3 ../ui.py"; N=0
shot() {
  N=$((N + 1)); local file; file="$(printf %02d $N)-$1.png"
  adb exec-out screencap -p >"$SHOTS/$file"; echo "@@SHOT $file"; base64 -w 1000 "$SHOTS/$file"; echo '@@END'
}
wait_for() { for _ in $(seq "$1"); do "${@:2}" && return; sleep 1; done; return 1; }
in_front() { adb shell dumpsys window | grep "mCurrentFocus=.* $PKG/" >/dev/null; }
focus() { adb shell dumpsys window | grep -m1 mCurrentFocus | tr -d '\r'; }
share_window() { focus | grep -i -E 'chooser|resolver' >/dev/null; }
say() { adb shell am broadcast -p $PKG -a diag --es how "$1" | tail -1; }
open_app() { adb shell am start -W -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -f 0x10200000 -n $PKG/.MainActivity | grep -E 'LaunchState|Error'; }
back_home() { for _ in 1 2 3 4 5 6; do in_front && return; adb shell input keyevent BACK; sleep 2; done; open_app; sleep 3; focus; }
records() {
  adb shell dumpsys activity activities | tr -d '\r' | grep -E '\* (Task|Hist|ActivityRecord)|^ +(Task|TaskFragment)\{|resultTo=|taskAffinity=|launchMode|ccludesParent|fillsParent|isibleRequested|llowCross|topResumed|ResumedActivity|launchedFromPackage|^ +Intent \{' | cut -c1-230 | head -60
}
try() { # <name> <open> <close>
  echo "=== $1: $2 then $3"; back_home; adb logcat -c
  say "$2"; wait_for 20 share_window || { echo 'no share window'; focus; }
  sleep 1; $UI tap '^(Quick Share|Nearby Share|Nearby)$' 10; sleep 13; focus; shot "$1-$3"; in_front && echo 'NOTE our page is already in front'
  records
  say "$3"; sleep 5; focus
  if in_front; then echo "RESULT $1 | $2 | $3 | closed"; else echo "RESULT $1 | $2 | $3 | NOT closed"; shot "$1-$3-after"; fi
  adb logcat -d -v time -s ActivityTaskManager:V BackgroundActivityStartController:V HiddenLink:V | grep -v 'connections from' | cut -c1-1500 | tail -14
}
adb install -r "$APK"; adb shell pm grant $PKG android.permission.POST_NOTIFICATIONS
echo "API $(adb shell getprop ro.build.version.sdk)"; adb shell dumpsys package com.google.android.gms | grep -E 'versionName|targetSdk' | head -3
open_app; sleep 6; focus; shot start
try unset open top
try unset openresult finish
try unset openresult both
echo '=== setting Quick Share up'
back_home; say open; wait_for 20 share_window; sleep 1; $UI tap '^(Quick Share|Nearby Share|Nearby)$' 10; sleep 6
for i in 1 2 3 4 5 6; do
  $UI text . | head -14; echo ..; shot "setup-$i"
  $UI tap '^(계속|다음|동의|동의함|사용|사용 설정|켜기|확인|완료|허용|앱 사용 중에만 허용|Continue|Next|Agree|I agree|Use|Turn on|OK|Done|Got it|Allow|While using the app|Not now|나중에|건너뛰기|Skip)$' 2 || break
  sleep 4
done
focus
try set open top
try set openresult finish
try set openresult both
echo '=== screen'
adb shell input keyevent SLEEP; sleep 4; adb shell input keyevent WAKEUP; sleep 1; adb shell wm dismiss-keyguard; sleep 3; focus; back_home
adb shell su 0 cat /data/data/$PKG/files/trial.txt | grep -E '화면|공유 창|잠' | tail -20
adb logcat -b crash -d | tail -20
