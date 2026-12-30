#!/usr/bin/env bash
# 실험: 인터넷도 다른 네트워크도 없는 기기에서 수신이 어떻게 되는지. 끊는 시간은 짧고, 무슨 일이 있어도 도로 잇는다.
set -uo pipefail
cd "$(dirname "$0")/../.."
swiftc -O ci/offline/main.swift -o /tmp/probe || exit 1
iphone/app/build-cli.sh >/dev/null || exit 1
networksetup -listnetworkserviceorder | head -20
SERVICE=$(networksetup -listnetworkserviceorder | grep -B1 'Device: en0)' | head -1 | sed 's/^([0-9*]*) //')
echo "서비스: $SERVICE"; sw_vers -productVersion
online() { sudo networksetup -setnetworkserviceenabled "$SERVICE" on; }
trap online EXIT
(sleep 100; online) >/dev/null 2>&1 &
say() { echo "$(date +%H:%M:%S.000) ==== $*"; }
rm -f /tmp/late; LOG=/tmp/offline.log
{
  /tmp/probe 78 /tmp/late &
  iphone/app/build/hiddenlink-cli --port 7890 --code 123456 --egress cellular --wifi --link none 2>&1 | while read -r line; do echo "$(date +%H:%M:%S.000) [2.0 서버] $line"; done &
  sleep 6
  say '끊음: 네트워크가 하나도 없음'; sudo networksetup -setnetworkserviceenabled "$SERVICE" off
  sleep 6; touch /tmp/late; say '이제 새로 엶'
  sleep 10
  say 'bridge100(172.20.10.1)을 만듦: 주소는 있지만 인터넷이 없음'
  sudo ifconfig bridge100 create; sudo ifconfig bridge100 inet 172.20.10.1/28 up
  sleep 10
  say '도로 이음'; online
  sleep 22
  say 'bridge100을 없앰'; sudo ifconfig bridge100 destroy
  sleep 8
  say 끝
} >"$LOG" 2>&1
kill $(jobs -p) 2>/dev/null
sort -s -k1,1 "$LOG" | cut -c1-260
