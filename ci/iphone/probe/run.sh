#!/usr/bin/env bash
# run.sh <시나리오>: IPv6만 있는 가짜 통신사에서 맥의 Network.framework가 IPv4 주소로 어떻게 나가는지 본다.
set -uo pipefail
cd "$(dirname "$0")/../../.." || exit 1
W=$(mktemp -d); SCENARIO=$1
(cd engine && go build -o "$W/carrier" ./internal/fakecarrier) || exit 1
for tool in probe ways; do xcrun --sdk macosx swiftc -swift-version 5 -O ci/iphone/probe/$tool.swift -o "$W/$tool" || exit 1; done
sw_vers | tr '\n' ' '; echo
mkfifo "$W/commands"
carrier() { # carrier <처음 명령...>
  sudo "$W/carrier" silent=9.9.9.9 "$@" <"$W/commands" >"$W/name" 2>"$W/carrier.log" & exec 9>"$W/commands"
  for _ in {1..50}; do [ -s "$W/name" ] && break; sleep 0.1; done
  IF=$(cat "$W/name"); echo "인터페이스 $IF"
  sudo ifconfig "$IF" inet6 2001:db8:64::2 prefixlen 64 up
}
service() { # service <이름> <인터페이스> <순위>: 시스템이 네트워크로 여기게 한다
  sudo scutil <<SC
d.init
d.add InterfaceName $2
d.add Addresses * 2001:db8:64::2
d.add PrefixLength * 64
d.add DestAddresses * ::
d.add Flags * 0
d.add Router 2001:db8:64::1
set State:/Network/Service/$1/IPv6
d.init
d.add ServerAddresses * 2001:db8:64::1
set State:/Network/Service/$1/DNS
d.init
d.add PrimaryRank $3
set State:/Network/Service/$1
SC
}
say() { echo "$1" >&9; echo "$(date +%s) 통신사에게: $1"; }
state() {
  echo "--- $1"; ifconfig "$IF" | sed 's/^/  /'; netstat -rn -f inet6 | grep -E "default|$IF" | sed 's/^/  /' | head -12
  netstat -rn -f inet | grep -E "default|$IF" | sed 's/^/  /' | head; scutil --dns | grep -B3 -A6 "2001:db8:64::1" | head -24 | sed 's/^/  /'
  echo "show State:/Network/Service/cell/NAT64" | scutil | sed 's/^/  /'; echo "list .*NAT64.*" | scutil | sed 's/^/  /'
}
case $SCENARIO in
normal) # 처음부터 잘 된다
  carrier; service cell "$IF" Last; sleep 3; state "3초 뒤"; "$W/probe" "$IF" 25 6 5; state "끝" ;;
late) # 이름 서버가 처음 20초 동안 답하지 않는다
  carrier "dns off"; service cell "$IF" Last; (sleep 20; say "dns on") & sleep 1; "$W/probe" "$IF" 75 6 12; state "끝" ;;
late-arpa) # 이름은 되는데 ipv4only.arpa만 처음 20초 동안 답이 없다
  carrier "arpa off"; service cell "$IF" Last; (sleep 20; say "arpa on") & sleep 1; "$W/probe" "$IF" 75 6 12; state "끝" ;;
none-arpa) # 처음 20초 동안 ipv4only.arpa가 없다고 한다
  carrier "arpa none"; service cell "$IF" Last; (sleep 20; say "arpa on") & sleep 1; "$W/probe" "$IF" 75 6 12; state "끝" ;;
scoped) # 시스템이 이 네트워크를 길로 치지 않는다 (순위 Scoped)
  carrier; service cell "$IF" Scoped; sleep 3; state "3초 뒤"; "$W/probe" "$IF" 25 6 5; state "끝" ;;
ways) # 인터페이스의 종류만 정했을 때와 인터페이스를 못 박았을 때
  carrier; service cell "$IF" Last; sleep 3; state "3초 뒤"; "$W/ways" "$IF" 2 12; state "끝" ;;
ways-silent) # 기본 네트워크의 이름 서버가 답하지 않는다. 답하지 않는 태블릿의 Wi-Fi에 붙은 것과 같다
  carrier; service cell "$IF" Last; sleep 2
  scutil --dns | head -20; echo "block drop out quick on en0 inet proto { udp tcp } from any to ! 8.8.8.8 port 53" | sudo pfctl -q -Ef - ; sudo pfctl -sr
  dscacheutil -flushcache; sudo killall -HUP mDNSResponder; sleep 1
  "$W/ways" "$IF" 2 20; sudo pfctl -q -d; state "끝" ;;
esac
echo "=== 통신사의 기록"; cut -c1-160 "$W/carrier.log" | head -150
echo "=== 시스템의 기록"
sudo log show --last 3m --info --debug --style compact --predicate 'eventMessage CONTAINS[c] "nat64" OR eventMessage CONTAINS[c] "ipv4only"' 2>/dev/null | cut -c1-330 | head -120
