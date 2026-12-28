#!/usr/bin/env bash
# 임시: 네트워크가 하나도 없을 때 케이블로 온 접속을 받는지 본다.
set -uo pipefail
cd "$(dirname "$0")/../../iphone/app" || exit 1
build/hiddenlink-cli --port 7896 --code 123456 --egress any --tethering --link none 2>&1 | python3 -u -c '
import sys, time
for line in sys.stdin: print(time.strftime("%H:%M:%S"), line, end="")' >offline.log &
sleep 3
cat >probe.py <<'PY'
import socket, time
last = None
def probe():
    try:
        with socket.create_connection(("127.0.0.1", 7896), timeout=2) as s:
            s.sendall(b"\5\1\2"); return "ok" if s.recv(2) == b"\5\2" else "closed"
    except OSError as e: return repr(e)
end = time.time() + 45
while time.time() < end:
    now = probe()
    if now != last: print(time.strftime("%H:%M:%S"), now, flush=True); last = now
    time.sleep(0.05)
PY
python3 probe.py >probe.log 2>&1 &
sleep 4; date +'%H:%M:%S en0 down'; sudo ifconfig en0 down; sleep 14; sudo ifconfig en0 up; date +'%H:%M:%S en0 up'
sleep 30
echo '--- 서버'; cat offline.log; echo '--- 접속'; cat probe.log; ifconfig en0 | head -8
kill $(jobs -p) 2>/dev/null
exit 0
