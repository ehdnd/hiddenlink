#!/usr/bin/env bash
# GitHub 러너에서 안드로이드 에뮬레이터를 켜고 부팅을 기다린다. 사용법: emulator.sh <API> [google_apis]
set -euo pipefail
API="$1"; FLAVOR="${2:-google_apis}"
BIN="$ANDROID_HOME/cmdline-tools/latest/bin"; ADB="$ANDROID_HOME/platform-tools/adb"
IMAGE="system-images;android-$API;$FLAVOR;x86_64"; LOG="${RUNNER_TEMP:-/tmp}/emulator.log"
# avdmanager 와 emulator 가 서로 다른 기본 폴더를 보므로 같은 곳으로 고정한다.
export ANDROID_USER_HOME="$HOME/.android" ANDROID_AVD_HOME="$HOME/.android/avd"
mkdir -p "$ANDROID_AVD_HOME"
sudo chmod 666 /dev/kvm
(yes 2>/dev/null || true) | "$BIN/sdkmanager" --licenses >/dev/null 2>&1 || true
"$BIN/sdkmanager" --install "$IMAGE" emulator platform-tools >/dev/null
"$ADB" start-server 2>/dev/null # 정식 빌드의 에뮬레이터는 켜지는 순간 이 컴퓨터의 adb 키를 받아 둔다. 그래서 키부터 만든다.
echo no | "$BIN/avdmanager" create avd -n hl -k "$IMAGE" --force >/dev/null
if [ -n "${EMULATOR_TABLET:-}" ]; then # 갤럭시 탭처럼 넓은 화면
  printf '%s\n' hw.lcd.width=1280 hw.lcd.height=800 hw.lcd.density=160 hw.keyboard=yes >>"$ANDROID_AVD_HOME/hl.avd/config.ini"
fi
case "$FLAVOR" in *playstore*) unset EMULATOR_LOCALE ;; esac # 정식 빌드는 언어를 바꿀 수 없다
nohup "$ANDROID_HOME/emulator/emulator" -avd hl -no-window -no-audio -no-boot-anim -no-snapshot \
  -gpu swiftshader_indirect -memory 3072 -cores 4 ${EMULATOR_LOCALE:+-change-locale "$EMULATOR_LOCALE"} >"$LOG" 2>&1 &
PID=$!
for i in $(seq 180); do
  kill -0 $PID 2>/dev/null || { echo "에뮬레이터가 종료됨:"; tail -40 "$LOG"; exit 1; }
  [ "$("$ADB" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ] && break
  [ "$i" = 180 ] && { echo "부팅 시간 초과:"; tail -40 "$LOG"; exit 1; }
  sleep 2
done
if [ -n "${EMULATOR_LOCALE:-}" ]; then # 언어를 바꾸느라 시스템이 한 번 다시 시작한다. 다 끝날 때까지 기다린다.
  ready=0
  for _ in $(seq 60); do
    if [ "$("$ADB" shell getprop persist.sys.locale | tr -d '\r')" = "$EMULATOR_LOCALE" ] &&
      "$ADB" shell pm path android >/dev/null 2>&1 && "$ADB" shell dumpsys window | grep -q 'mCurrentFocus=Window'; then
      ready=$((ready + 1))
    else
      ready=0
    fi
    [ "$ready" -ge 6 ] && break
    sleep 1
  done
  echo "언어 $("$ADB" shell getprop persist.sys.locale), 준비 $ready"
fi
"$ADB" shell settings put global window_animation_scale 0
"$ADB" shell input keyevent 82
echo "booted API $API after $((i * 2)) s"
