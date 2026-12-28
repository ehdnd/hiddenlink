#!/usr/bin/env bash
# 임시: 네트워크가 하나도 없을 때 케이블로 온 접속을 받는지 본다. 7896은 네트워크가 있을 때, 7897은 없을 때 켠다.
set -uo pipefail
cd "$(dirname "$0")/../../iphone/app" || exit 1
serve() {
  build/hiddenlink-cli --port $1 --code 123456 --egress any --tethering --link none 2>&1 | python3 -u -c '
import sys, time
for line in sys.stdin: print(time.strftime("%H:%M:%S"), line, end="")' >offline-$1.log &
}
serve 7896
sleep 3
cat >probe.py <<'PY'
import socket, sys, time
last = None; port = int(sys.argv[1]); count = 0
def probe():
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=2) as s:
            s.sendall(b"\5\1\2"); return "ok" if s.recv(2) == b"\5\2" else "closed"
    except OSError as e: return repr(e)
end = time.time() + 40
while time.time() < end:
    now = probe(); count += 1
    if now != last: print(time.strftime("%H:%M:%S"), now, flush=True); last = now
    time.sleep(0.05)
print(count, "tries")
PY
python3 probe.py 7896 >probe-7896.log 2>&1 &
python3 probe.py 7897 >probe-7897.log 2>&1 &
sleep 4; date +'%H:%M:%S en0 down'; sudo ifconfig en0 down; sleep 3; date +'%H:%M:%S 7897 켬'; serve 7897; sleep 11; sudo ifconfig en0 up; date +'%H:%M:%S en0 up'
sleep 24
for port in 7896 7897; do echo "--- 서버 $port"; cat offline-$port.log; echo "--- 접속 $port"; cat probe-$port.log; done
kill $(jobs -p) 2>/dev/null
exit 0
