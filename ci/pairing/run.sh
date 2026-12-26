#!/usr/bin/env bash
# 탭의 무선 디버깅에 여섯 자리 코드로 페어링하고 셸 명령을 실행해 본다.
set -uo pipefail
cd "$(dirname "$0")"; UI="python3 ../ui.py"; K=/tmp/adbkey; rm -f $K
go build -o /tmp/adbtry . || exit 1
echo "$(adb shell getprop ro.build.fingerprint) debuggable=$(adb shell getprop ro.debuggable)"
adb shell svc wifi enable
for _ in $(seq 30); do adb shell cmd wifi status | grep -q 'connected to' && break; sleep 1; done; adb shell cmd wifi status | grep -i 'connected' | cut -c1-120
adb shell settings put global development_settings_enabled 1
adb shell settings put global adb_wifi_enabled 1; sleep 2
echo "--- 처음 켤 때의 화면"; $UI text .
$UI tap '(?i)always allow' 5; $UI tap '^(Allow|ALLOW)$' 5; sleep 2
echo "adb_wifi_enabled=$(adb shell settings get global adb_wifi_enabled) tls_port=$(adb shell getprop service.adb.tls.port)"
adb shell am start -a android.settings.APPLICATION_DEVELOPMENT_SETTINGS --es :settings:fragment_args_key toggle_adb_wireless >/dev/null
sleep 3; echo "--- 개발자 옵션"; $UI text . | head -40
$UI tap '^Wireless debugging$' 3; sleep 2; echo "--- 무선 디버깅"; $UI text .
CONNECT=$($UI text . | grep -m1 -o -E '^[0-9.]+:[0-9]+$' | cut -d: -f2)
$UI tap 'Pair device with pairing code' 8; sleep 2; echo "--- 코드 창"; S=$($UI text .); echo "$S"
CODE=$(grep -m1 -o -E '^[0-9]{6}$' <<<"$S"); PORT=$(grep -o -E '[0-9.]+:[0-9]+$' <<<"$S" | tail -1 | cut -d: -f2)
echo "code=$CODE pair=$PORT connect=$CONNECT"
adb forward tcp:$PORT tcp:$PORT; adb forward tcp:$CONNECT tcp:$CONNECT
echo "--- 페어링 전 접속"; /tmp/adbtry shell 127.0.0.1:$CONNECT id $K
echo "--- 틀린 코드"; /tmp/adbtry pair 127.0.0.1:$PORT 000000 $K
echo "--- 맞는 코드"; /tmp/adbtry pair 127.0.0.1:$PORT "$CODE" $K; RESULT=$?
sleep 1; $UI text . | tail -8
echo "--- 페어링 뒤 접속"; /tmp/adbtry shell 127.0.0.1:$CONNECT 'id; getprop ro.build.version.sdk' $K || RESULT=1
adb logcat -d -v brief | grep -i -E 'pairing|AdbDebugging|adbd' | tail -15 | cut -c1-200
exit $RESULT
