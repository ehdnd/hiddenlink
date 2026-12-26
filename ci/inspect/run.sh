#!/usr/bin/env bash
# 테더링 권한 검사와 셸 권한 위임이 시스템 코드에서 어떻게 처리되는지 바이트코드로 확인한다.
set -uo pipefail
PATH="$ANDROID_HOME/platform-tools:$ANDROID_HOME/build-tools/36.0.0:$PATH"
adb root >/dev/null 2>&1; sleep 2; adb wait-for-device
W=$(mktemp -d); cd "$W"
echo "##### cmd wifi"; adb shell cmd wifi help | grep -i -A14 -E 'softap|hidden' | head -70
T=$(adb shell 'ls /apex/com.android.tethering/priv-app/*/*.apk' | tr -d '\r' | grep -i tether | head -1); echo "tethering: $T"
adb pull "$T" t.apk >/dev/null; adb pull /system/framework/services.jar . >/dev/null
mkdir t s; (cd t && unzip -q ../t.apk 'classes*.dex'); (cd s && unzip -q ../services.jar 'classes*.dex')
for d in t/*.dex; do dexdump -d "$d" >>t.txt 2>/dev/null; done
for d in s/*.dex; do dexdump -d "$d" >"$d.txt" 2>/dev/null & done; wait
show() { # regex files...
  local re=$1; shift
  awk -v re="$re" '/^[0-9a-f]+: +[|][[][0-9a-f]+[]] /{on = ($0 ~ re)} on && /[|]/ {sub(/^[^|]*[|]/, ""); print} /^      catches/ {on=0}' "$@"
}
echo "##### tethering"
show 'TetheringService.*[.](hasTetherChangePermission|checkAndNotifyCommonError|startTethering|isDeviceOwner|hasNetworkSettingsPermission)[A-Za-z$0-9]*:' t.txt
show 'connectivity[.]tethering[.]Tethering[.](startTethering|isTetheringWithSoftApConfigEnabled|startTetheringInternal)[A-Za-z$0-9]*:' t.txt
echo "##### delegate"
show '(startDelegateShellPermissionIdentity|stopDelegateShellPermissionIdentity|instrumentWithoutRestart):' s/*.txt
echo "##### who stops delegation"
awk '/^[0-9a-f]+: +[|][[][0-9a-f]+[]] /{m=$3} /(stopShellPermissionIdentityDelegation|stopDelegateShellPermissionIdentity|removeShellPermission)[A-Za-z]*:/ && /invoke/ {print m, "=>", $0}' s/*.txt | cut -c1-300
