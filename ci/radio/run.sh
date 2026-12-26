#!/usr/bin/env bash
# 무선 계층 시험. 가상 Wi-Fi 칩(mac80211_hwsim) 3개로 실제 802.11 프레임을 주고받는다.
#   tab  = 갤럭시탭 : 이름을 숨긴 AP (안드로이드와 같은 hostapd)
#   ios  = 아이폰   : 이름을 직접 입력해 접속하는 클라이언트
#   by   = 구경꾼   : 접속하지 않고 주변 Wi-Fi를 검색만 하는 남의 기기
# 확인: 구경꾼의 목록에 이름이 없는가, 이름을 아는 아이폰은 붙는가, 붙어 있는 동안에도 안 보이는가.
set -euo pipefail
SSID=hl-4821 PASS=k7m2q9x4w8n3
WORK="$(mktemp -d)"; FAILED=0
say() { printf '%s\n' "$*"; }
check() { if [ "$1" = "$2" ]; then say "PASS  $3"; else say "FAIL  $3 (기대 $2, 실제 $1)"; FAILED=1; fi; }

cleanup() {
  set +e
  for f in "$WORK"/*.pid; do [ -e "$f" ] && kill "$(cat "$f")" 2>/dev/null; done
  for n in tab ios by; do ip netns del $n 2>/dev/null; done
  sleep 1; modprobe -r mac80211_hwsim 2>/dev/null; rm -rf "$WORK"
}
trap cleanup EXIT

modprobe mac80211_hwsim radios=3
sleep 1; rfkill unblock all 2>/dev/null || true
for n in tab ios by; do
  phy=$(ls /sys/class/ieee80211 | sort -V | sed -n 1p)
  dev=$(ls "/sys/class/ieee80211/$phy/device/net" | head -1)
  ip netns add $n; iw phy "$phy" set netns name $n
  ip -n $n link set lo up; ip -n $n link set "$dev" name wl0
done
BSSID=$(ip netns exec tab cat /sys/class/net/wl0/address)
ip -n by link set wl0 up

start_ap() { # hidden(0|1)
  [ -e "$WORK/ap.pid" ] && kill "$(cat "$WORK/ap.pid")" && sleep 1
  cat >"$WORK/ap.conf" <<CONF
interface=wl0
driver=nl80211
ssid=$SSID
ignore_broadcast_ssid=$1
hw_mode=g
channel=6
ieee80211n=1
wpa=2
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
wpa_passphrase=$PASS
CONF
  ip netns exec tab hostapd -B -P "$WORK/ap.pid" "$WORK/ap.conf" >"$WORK/ap.log"
  ip -n tab addr replace 192.168.49.1/24 dev wl0; sleep 1
}
# 구경꾼의 Wi-Fi 목록: 찾은 AP마다 "BSSID|이름". 이름을 숨긴 AP는 이름 칸이 빈다.
scan() {
  local raw
  raw=$(ip netns exec by iw dev wl0 scan flush 2>&1) || { echo "검색 실패: $raw"; return; }
  awk 'function out() { if (b != "") print b "|" s }
       /^BSS /     { out(); b = substr($2, 1, 17); s = "" }
       /^\tSSID:/  { s = $0; sub(/^\tSSID: ?/, "", s); gsub(/\\x00/, "", s) }
       END         { out() }' <<<"$raw"
}
join() { # scan_ssid(0|1)
  cat >"$WORK/sta.conf" <<CONF
ctrl_interface=$WORK/ctrl
network={
  ssid="$SSID"
  scan_ssid=$1
  psk="$PASS"
}
CONF
  ip netns exec ios wpa_supplicant -B -P "$WORK/sta.pid" -i wl0 -c "$WORK/sta.conf" >"$WORK/sta.log"
  for _ in $(seq 20); do
    ip netns exec ios wpa_cli -p "$WORK/ctrl" -i wl0 status 2>/dev/null | grep -q '^wpa_state=COMPLETED' && { echo joined; return; }
    sleep 0.5
  done; echo no
}
leave() { kill "$(cat "$WORK/sta.pid")" 2>/dev/null; rm -f "$WORK/sta.pid"; sleep 1; }

say "== 1. 비교 기준: 이름을 숨기지 않은 AP"
start_ap 0; LIST=$(scan); say "구경꾼의 목록: $LIST"
check "$LIST" "$BSSID|$SSID" "숨기지 않으면 구경꾼에게 이름이 보인다"

say "== 2. 이름을 숨긴 AP"
start_ap 1
ip link set hwsim0 up; tcpdump -i hwsim0 -w "$WORK/air.pcap" -U >/dev/null 2>&1 & echo $! >"$WORK/dump.pid"
LIST=$(scan); say "구경꾼의 목록: $LIST"
check "$LIST" "$BSSID|" "전파는 잡히지만 이름 칸이 비어 있다"

say "== 3. 아이폰 접속"
check "$(join 0)" no "이름을 검색하지 않는 기기는 숨긴 AP를 찾지 못한다"; leave
check "$(join 1)" joined "이름을 직접 입력한 아이폰은 접속된다"
ip -n ios addr add 192.168.49.50/24 dev wl0
check "$(ip netns exec ios ping -c 3 -i 0.2 -W 1 192.168.49.1 >/dev/null 2>&1 && echo ok)" ok "탭과 통신된다"

say "== 4. 접속해 있는 동안의 노출"
# 검색 한 번이 AP를 놓치는 일은 흔하다. 그래서 "못 찾음"과 "이름 없이 찾음"을 따로 센다.
BLANK=0 NAMED=0 OTHER=0
for i in $(seq 20); do
  LIST=$(scan); say "  검색 $i: ${LIST:-못 찾음}"
  case "$LIST" in "$BSSID|") BLANK=$((BLANK + 1)) ;; *"$SSID"*) NAMED=$((NAMED + 1)) ;; *) OTHER=$((OTHER + 1)) ;; esac
  sleep 0.3
done
say "이름 없이 찾음 $BLANK, 이름이 보임 $NAMED, 못 찾거나 실패 $OTHER"
check "$NAMED" 0 "접속 중 20번 검색해도 이름이 한 번도 안 보인다"
check "$([ "$BLANK" -ge 5 ] && echo ok)" ok "그중 5번 이상은 전파를 실제로 찾았다(헛시험이 아니다)"

say "== 5. 한계: 전파를 감청하면"
kill "$(cat "$WORK/dump.pid")"; rm "$WORK/dump.pid"; sleep 1
tcpdump -r "$WORK/air.pcap" -e 2>/dev/null >"$WORK/air.txt" || true
BEACONS=$(grep -c 'Beacon (' "$WORK/air.txt" || true); LEAKED=$(grep -c "Beacon ($SSID)" "$WORK/air.txt" || true)
say "수집한 비콘: $BEACONS, 그중 이름이 담긴 비콘: $LEAKED"
say "이름이 담긴 검색·접속 프레임: $(grep -E 'Probe (Request|Response)|Assoc Request' "$WORK/air.txt" | grep -c "($SSID)" || true)"
check "$([ "$BEACONS" -gt 20 ] && echo "$LEAKED")" 0 "상시 방송(비콘)에는 이름이 없다"
exit $FAILED
