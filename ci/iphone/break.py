"""Temporary: which breaks look like a normal end to the target, and what the server saw."""
import collections, re, socket, struct, subprocess, sys, threading, time
probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); probe.connect(("192.0.2.1", 9)); ip = probe.getsockname()[0]
target = socket.create_server((ip, 0), backlog=512)
seen = {}
def one(c, port):
    n = 0
    try:
        while part := c.recv(65536): n += len(part)
        how = "END"
    except OSError as e: how = "reset"
    seen[port] = (how, n); c.close()
def serve():
    while True:
        try: c, a = target.accept()
        except OSError as e: print("accept", e); continue
        threading.Thread(target=one, args=(c, a[1]), daemon=True).start()
threading.Thread(target=serve, daemon=True).start()
host = b"\1" + socket.inet_aton(ip) + struct.pack(">H", target.getsockname()[1])
for command, data in [(1, b"half"), (0x81, b"\0\0\0\4half")]:
    seen.clear(); mine = set()
    for i in range(1000):
        c = socket.create_connection(("127.0.0.1", 7890), timeout=10); mine.add(c.getsockname()[1])
        c.sendall(b"\5\1\2\1\3tab\6" + b"123456" + bytes([5, command, 0]) + host + data)
        got = b""
        while len(got) < 4: got += c.recv(4 - len(got))
        time.sleep(i % 20 * 0.00015)
        c.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0)); c.close()
    time.sleep(2)
    print(f"==== command {command:#x}: {dict(collections.Counter(seen.values()))}, never reached {1000 - len(seen)}")
    groups = collections.defaultdict(collections.Counter)
    for line in open(sys.argv[1]):
        m = re.match(r"TRACE client=(\d+) up=(\S+) upstate=(.*)", line)
        if not m or int(m[1]) not in mine: continue
        how = seen.get(int(m[2]) if m[2] != "-" else 0, ("unknown", 0))
        groups[how][m[3].strip()] += 1
    for how, traces in groups.items():
        print("--", how, sum(traces.values()))
        for text, n in traces.most_common(12): print(f"   {n:4} {text}")
