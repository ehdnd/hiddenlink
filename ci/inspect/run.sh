#!/usr/bin/env bash
# 일반 앱의 LOHS 요청을 시스템이 어떻게 처리하는지 바이트코드로 확인한다.
set -uo pipefail
PATH="$ANDROID_HOME/platform-tools:$ANDROID_HOME/build-tools/36.0.0:$PATH"
adb root >/dev/null 2>&1; sleep 2; adb wait-for-device
W=$(mktemp -d); cd "$W"
for j in service-wifi.jar framework-wifi.jar; do adb pull /apex/com.android.wifi/javalib/$j . >/dev/null; done
mkdir s f; (cd s && unzip -q ../service-wifi.jar 'classes*.dex'); (cd f && unzip -q ../framework-wifi.jar 'classes*.dex')
for d in s/*.dex; do dexdump -d "$d" >>s.txt 2>/dev/null & done; wait
for d in f/*.dex; do dexdump -d "$d" >>f.txt 2>/dev/null; done
show() { # file regex
  awk -v re="$2" '/^[0-9a-f]+: +[|][[][0-9a-f]+[]] /{on = ($0 ~ re)} on && /[|]/ {sub(/^[^|]*[|]/, ""); print} /^      catches/ {on=0}' "$1"
}
echo "##### callers"
awk '/^[0-9a-f]+: +[|][[][0-9a-f]+[]] /{m=$3} /generateLocalOnlyHotspotConfig:|LohsSoftApTracker;.startForFirst|getRequestorWsPriority:/ && /invoke/ {print m, "=>", $0}' s.txt | cut -c1-330
echo "##### service"
show s.txt 'LohsSoftApTracker[.]start'
show s.txt 'WorkSourceHelper[.](getRequestorWsPriority|hasAnyPrivileged[A-Za-z]*)'
show s.txt 'WifiServiceImpl[$]LohsSoftApTracker[.](start|canStart|isCustom|lambda)[A-Za-z$0-9]*:'
echo "##### hidden"
awk '/^[0-9a-f]+: +[|][[][0-9a-f]+[]] /{m=$3} /setHiddenSsid:/ && /invoke/ {print m}' s.txt
