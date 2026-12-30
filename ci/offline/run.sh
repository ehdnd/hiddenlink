#!/usr/bin/env bash
# 실험: 가짜 이더넷 선(feth)의 한쪽이 아이폰, 다른 쪽이 태블릿이다. 아이폰 쪽 주소를 없앴다가 돌려놓는다.
set -uo pipefail
cd "$(dirname "$0")/../.."
swiftc -O ci/offline/main.swift -o /tmp/probe || exit 1
(cd engine && go build -o /tmp/peer ./offline) || exit 1
sw_vers -productVersion
sudo ifconfig feth0 create; sudo ifconfig feth1 create; sudo ifconfig feth0 peer feth1
sudo ifconfig feth0 inet 172.20.10.1/28 up; sudo ifconfig feth1 up; ifconfig feth0; ifconfig feth1
say() { echo "$(date +%H:%M:%S.000) ==== $*"; }
LOG=/tmp/offline.log
{
  /tmp/probe 175 & sleep 1
  sudo /tmp/peer feth1 172.20.10.1 170 &
  sleep 5
  say '1. 주소를 없앰 (8초)'; sudo ifconfig feth0 delete 172.20.10.1; sleep 8; sudo ifconfig feth0 inet 172.20.10.1/28; say '1. 주소가 돌아옴'
  sleep 15
  say '2. 선을 뽑고 주소도 없앰 (8초)'; sudo ifconfig feth1 down; sleep 1; sudo ifconfig feth0 delete 172.20.10.1; ifconfig feth0 | grep status; sleep 7
  sudo ifconfig feth1 up; sleep 1; sudo ifconfig feth0 inet 172.20.10.1/28; say '2. 선과 주소가 돌아옴'
  sleep 15
  say '3. 인터페이스를 끄고 주소도 없앰 (8초)'; sudo ifconfig feth0 delete 172.20.10.1; sudo ifconfig feth0 down; sleep 8
  sudo ifconfig feth0 up; sudo ifconfig feth0 inet 172.20.10.1/28; say '3. 돌아옴'
  sleep 15
  say '4. 주소를 없앰 (30초)'; sudo ifconfig feth0 delete 172.20.10.1; sleep 30; sudo ifconfig feth0 inet 172.20.10.1/28; say '4. 주소가 돌아옴'
  sleep 45
  say 끝
} >"$LOG" 2>&1
kill $(jobs -p) 2>/dev/null
sort -s -k1,1 "$LOG" | cut -c1-240 | head -400
