#!/bin/bash
# HiddenLink test bench: a tablet, an iPhone and an internet as network namespaces on one Linux machine.
#
#   sudo bench/run.sh ENGINE [SING_BOX]
#
# ENGINE    the engine: cd engine && CGO_ENABLED=0 go build -o /tmp/engine .
# SING_BOX  optional: plays a third-party iPhone proxy and checks our iPhone server from the outside
#
# Both can also be given as environment variables. Prints PASS, FAIL or SKIP for every check; the exit code is 0
# only without a FAIL. Needs root, python3 3.12 or later, iproute2, iptables and util-linux.
set -euo pipefail

engine=${1:-${ENGINE:-}}
sing_box=${2:-${SING_BOX:-}}
for program in "$engine" ${sing_box:+"$sing_box"}; do
  if [ ! -f "$program" ] || [ ! -x "$program" ]; then
    echo "'$program' is not a program" >&2
    sed -n '4,7p' "$0" >&2
    exit 2
  fi
done
[ "$(id -u)" = 0 ] || { echo "run.sh needs root" >&2; exit 2; }
python3 -c 'import os; os.setns' || { echo "python3 is older than 3.12" >&2; exit 2; }
engine=$(realpath "$engine")
if [ -n "$sing_box" ]; then sing_box=$(realpath "$sing_box"); fi
cd "$(dirname "$0")"

exec 9>/run/lock/hiddenlink-bench
flock -n 9 || { echo "another bench is running" >&2; exit 2; }

export ENGINE_UID=10123 PYTHONDONTWRITEBYTECODE=1
work=$(mktemp -d)
cleanup() {
  status=$?
  trap - EXIT
  ./topo.sh down
  uname -r; iptables --version
  for f in "$work"/stray-*; do echo "=== $f"; head -n 120 "$f"; done
  if [ $status = 0 ]; then
    rm -r "$work"
  else
    tail -n 25 "$work"/*.* || true
    echo "All logs are in $work"
  fi
  exit $status
}
trap cleanup EXIT
trap 'exit 130' INT TERM

./topo.sh up
timeout 300 ip netns exec tab python3 scenarios.py --engine "$engine" ${sing_box:+--sing-box "$sing_box"} \
  --work "$work" 9>&- &
wait $!  # unlike a program in the foreground, this lets a signal through to the trap
