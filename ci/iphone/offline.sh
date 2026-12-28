#!/usr/bin/env bash
# 임시: 주소가 바뀔 때 수신이 닫혀 있는 틈을 잰다.
set -uo pipefail
cd "$(dirname "$0")/../../iphone/app" || exit 1
build/hiddenlink-cli --port 7896 --code 123456 --egress any --tethering --link bridge100 >gap-server.log 2>&1 &
sleep 3
cat >probe.py <<'PY'
import socket, struct, subprocess, threading, time
gaps, count, slow, stop = [], [0], [0.0], False
def probe():
    begun = None
    while not stop:
        start = time.monotonic()
        try:
            with socket.create_connection(("127.0.0.1", 7896), timeout=2) as s:
                s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                s.sendall(b"\5\1\2"); result = "ok" if s.recv(2) == b"\5\2" else "closed"
        except OSError as e: result = repr(e)
        now = time.monotonic(); count[0] += 1
        if result == "ok":
            slow[0] = max(slow[0], now - start)
            if begun: gaps.append((round((now - begun) * 1000, 1), last)); begun = None
        elif not begun: begun = start; last = result
        time.sleep(0.0005)
thread = threading.Thread(target=probe); thread.start()
def bridge(*a): subprocess.run(["sudo", "ifconfig", "bridge100", *a], check=True)
for n in range(10):
    bridge("create"); time.sleep(0.4)
    bridge("inet", "172.20.10.1", "netmask", "255.255.255.240", "up"); time.sleep(1.3)
    bridge("destroy"); time.sleep(1.3)
stop = True; thread.join()
print(count[0], "번 걸어 봄, 가장 오래 걸린 것", round(slow[0] * 1000, 1), "ms, 막힌 틈", len(gaps), "번:", gaps)
PY
python3 probe.py; grep -c 'not listening' gap-server.log; tail -4 gap-server.log
kill $(jobs -p) 2>/dev/null
exit 0
