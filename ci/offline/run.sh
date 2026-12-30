#!/usr/bin/env bash
# 실험: 가짜 이더넷 선(feth)의 한쪽이 아이폰, 다른 쪽이 태블릿이다. 아이폰 쪽 주소를 없앴다가 돌려놓는다. 진짜 서버를 거친다.
set -uo pipefail
cd "$(dirname "$0")/../.."
iphone/app/build-cli.sh || exit 1
(cd engine && go build -o /tmp/peer ./offline) || exit 1
OWN=$(ipconfig getifaddr en0); echo "en0: $OWN"
sudo ifconfig feth0 create; sudo ifconfig feth1 create; sudo ifconfig feth0 peer feth1
sudo ifconfig feth0 inet 172.20.10.1/28 up; sudo ifconfig feth1 up
say() { echo "$(date +%H:%M:%S.000) ==== $*"; }
LOG=/tmp/offline.log
{
  iphone/app/build/hiddenlink-cli --port 7890 --code 123456 --egress any --tethering --link feth0 2>&1 | while read -r line; do echo "$(date +%H:%M:%S.000) [서버] $line"; done &
  sleep 3
  sudo /tmp/peer feth1 172.20.10.1 330 "$OWN" &
  sleep 6
  for seconds in 3 8 15 25 40; do
    say "주소를 없앰 (${seconds}초)"; sudo ifconfig feth0 delete 172.20.10.1; sleep $seconds; sudo ifconfig feth0 inet 172.20.10.1/28; say '주소가 돌아옴'
    sleep $((seconds + 12))
  done
  say "선까지 뽑음 (8초)"; sudo ifconfig feth1 down; sleep 1; sudo ifconfig feth0 delete 172.20.10.1; sleep 6; sudo ifconfig feth1 up; sleep 1; sudo ifconfig feth0 inet 172.20.10.1/28; say '돌아옴'
  sleep 20
  say '다른 주소를 받음'; sudo ifconfig feth0 delete 172.20.10.1; sleep 2; sudo ifconfig feth0 inet 172.20.10.3/28
  sleep 5
  say 끝
} >"$LOG" 2>&1
sudo pkill peer; pkill hiddenlink-cli
sort -s -k1,1 "$LOG" | cut -c1-240 | head -500
