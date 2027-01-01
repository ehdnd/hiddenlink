#!/bin/bash
# The real topology as three network namespaces, with the interface names of the real devices.
#
#   tab   Galaxy Tab: its own hidden access point ap0, no internet, routing like Android with a VPN
#   ios   iPhone with the hotspot off: Wi-Fi client en0 and cellular interfaces pdp_ip*
#   net   the internet: resolvers 1.1.1.1 and 8.8.8.8, test servers 203.0.113.10 and .11 (inet.py)
#
#   tab ap0 192.168.49.1 ------ en0 192.168.49.50 ios pdp_ip0 10.64.0.2 ------ 10.64.0.1 net
#                                                 ios pdp_ip1 10.64.1.2 ------ 10.64.1.1 net   gets broken by scenarios
#                                                 ios pdp_ip2 IPv6 only ------           net   if the kernel has IPv6
#   lossylink.py adds pdp_ip3 10.64.3.2, a slow and lossy link.
#
# Usage: topo.sh up|down        Needs root. Both remove whatever still runs in namespaces with these names.
set -euo pipefail

down() {
  for ns in $(ip netns list | awk '$1 ~ /^(tab|ios|net)$/ { print $1 }'); do
    ip netns pids "$ns" | xargs -r kill -9
    ip netns del "$ns"
  done
  rm -rf /etc/netns/ios
}

up() {
  down
  for ns in tab ios net; do
    ip netns add $ns
    # A machine with Docker makes routers of all new namespaces. Tablets and phones are none.
    ip netns exec $ns sysctl -qw net.ipv4.ip_forward=0 net.ipv4.conf.{all,default}.rp_filter=0
    ip -n $ns link set lo up
  done
  # The receive buffers that Android gives a device that has nothing but a VPN.
  ip netns exec tab sysctl -qw net.ipv4.tcp_rmem="4096 87380 110208"

  ip link add ap0 netns tab type veth peer name en0 netns ios
  ip -n tab addr add 192.168.49.1/24 dev ap0
  ip -n ios addr add 192.168.49.50/24 dev en0
  ip -n tab link set ap0 up
  ip -n ios link set en0 up

  # The kernel's own answers, as to a packet for a closed socket, belong to no program. They go back where the
  # packet came from, so that they do not count as leaks.
  ip netns exec ios sysctl -qw net.ipv4.fwmark_reflect=1
  for n in 0 1 3; do
    ip netns exec ios iptables -t mangle -A PREROUTING -i pdp_ip$n -j MARK --set-mark 10$n
    ip -n ios rule add fwmark 10$n lookup 10$n
  done

  for n in 0 1; do
    ip link add pdp_ip$n netns ios type veth peer name wan$n netns net
    ip -n net addr add 10.64.$n.1/30 dev wan$n
    ip -n ios addr add 10.64.$n.2/30 dev pdp_ip$n
    ip -n net link set wan$n up
    ip -n ios link set pdp_ip$n up
    ip -n ios route add default via 10.64.$n.1 dev pdp_ip$n metric 10$n
    ip -n ios route add default via 10.64.$n.1 dev pdp_ip$n table 10$n
  done
  # The tablet's DHCP server names the tablet as router, although there is no internet behind it.
  # Here that route even wins: whatever the iPhone server does not tie to cellular fails or shows up as a leak.
  ip -n ios route add default via 192.168.49.1 dev en0

  # Our app is excluded from its own VPN and only gets to the access point's subnet.
  # All other apps get the routes of the VPN (table 100).
  ip -n tab rule add priority 100 uidrange "$ENGINE_UID-$ENGINE_UID" lookup main
  ip -n tab rule add priority 101 uidrange "$ENGINE_UID-$ENGINE_UID" unreachable
  ip -n tab rule add priority 200 lookup 100

  for address in 1.1.1.1 8.8.8.8 203.0.113.10 203.0.113.11; do ip -n net addr add $address/32 dev lo; done
  ip netns exec net sysctl -qw net.ipv4.ip_forward=1
  ip -n net route add unreachable 203.0.113.99
  ip -n net route add blackhole 198.51.100.0/24

  if [ -e /proc/net/if_inet6 ]; then ipv6_only_carrier; fi
  meters
}

# A carrier without IPv4, but with NAT64 and DNS64. The iPhone learns the prefix 2001:db8:6464::/96 from the
# carrier's resolver. Nothing is translated: the servers simply have the translated addresses.
ipv6_only_carrier() {
  ip netns exec tab sysctl -qw net.ipv6.conf.all.disable_ipv6=1
  ip netns exec ios sysctl -qw net.ipv6.conf.en0.disable_ipv6=1
  mkdir -p /etc/netns/ios
  echo "nameserver 2001:db8:64::1" >/etc/netns/ios/resolv.conf
  ip link add pdp_ip2 netns ios type veth peer name wan2 netns net
  ip -n net addr add 2001:db8:64::1/64 dev wan2 nodad
  ip -n ios addr add 2001:db8:64::2/64 dev pdp_ip2 nodad
  ip -n net link set wan2 up
  ip -n ios link set pdp_ip2 up
  ip -n ios route add default via 2001:db8:64::1 dev pdp_ip2
  for address in 2606:4700:4700::1111 2001:db8:6464::{1.1.1.1,8.8.8.8,203.0.113.10,203.0.113.11}; do
    ip -n net addr add $address/128 dev lo nodad
  done
}

# Count every packet on the Wi-Fi that has no business there. The proxies of the scenarios use ports 7890-7899.
meters() {
  meter tab ap0 --dport
  meter ios en0 --sport
  # Only the engine may open connections. Later packets can also come from the kernel itself, which is no user.
  ip netns exec tab iptables -A OUTPUT -o ap0 -p tcp --syn -m owner ! --uid-owner "$ENGINE_UID" -j stray
}

meter() {
  ip netns exec "$1" iptables -N stray
  ip netns exec "$1" iptables -A stray -j ACCEPT
  ip netns exec "$1" iptables -A OUTPUT -o "$2" ! -p tcp -j stray
  ip netns exec "$1" iptables -A OUTPUT -o "$2" -p tcp ! "$3" 7890:7899 -j stray
}

ENGINE_UID=${ENGINE_UID:-10123}
case "${1:-}" in
  up | down) "$1" ;;
  *) echo "usage: topo.sh up|down" >&2; exit 2 ;;
esac
