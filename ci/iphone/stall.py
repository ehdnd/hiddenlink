"""How long does a download stand still when the address goes away for some seconds? Repeats it and shows the sockets of a long one."""
import argparse, importlib.util, os, subprocess, sys, threading, time
spec = importlib.util.spec_from_file_location("t", os.path.join(os.path.dirname(__file__), "../../iphone/app/Tests/test-server.py"))
t = importlib.util.module_from_spec(spec); spec.loader.exec_module(t)
t.options = argparse.Namespace(server=("127.0.0.1", 7894), code="123456", target_ip=t.own_address())
block = os.urandom(1 << 16); SIZE = 120

def trickle(connection):
    for _ in range(SIZE):
        connection.sendall(block); time.sleep(0.05)
    connection.shutdown(t.socket.SHUT_WR)

def sockets():
    out = subprocess.run("netstat -anv -p tcp | grep -E 'Recv-Q|172\\.20\\.10' | cut -c1-150", shell=True, capture_output=True, text=True).stdout
    return out

def once(leftover, away):
    if leftover:
        with t.hotspot_at("172.20.10.1"), t.enter("172.20.10.1", t.TcpTarget(t.echo).port) as quiet:
            time.sleep(1.5); assert t.is_alive(quiet)
            t.bridge("inet", "172.20.10.1", "delete"); time.sleep(1.5)
    port = t.TcpTarget(t.echo).port
    result = {}
    with t.hotspot_at("172.20.10.1"):
        hotspot = t.enter("172.20.10.1", port); download = t.enter("172.20.10.1", t.TcpTarget(trickle).port)
        download.settimeout(90)
        seen = [time.monotonic(), 0]
        def read():
            try:
                while data := download.recv(65536):
                    now = time.monotonic(); gap = now - seen[0]
                    if gap > result.get("gap", 0): result["gap"] = gap
                    seen[0] = now; seen[1] += len(data)
                result["end"] = "ok" if seen[1] == SIZE * len(block) else f"short {seen[1]}"
            except OSError as e:
                result["end"] = f"{type(e).__name__} {e} after {seen[1]}"
        reader = threading.Thread(target=read, daemon=True); reader.start()
        time.sleep(1.5); assert t.is_alive(hotspot)
        t.bridge("inet", "172.20.10.1", "delete"); time.sleep(away)
        t.bridge("inet", "172.20.10.1", "netmask", t.NETMASK); back = time.monotonic()
        alive = t.is_alive(hotspot); answered = time.monotonic() - back
        shown = 0
        while reader.is_alive() and time.monotonic() - back < 75:
            reader.join(1)
            if reader.is_alive() and time.monotonic() - seen[0] > away + 4 + 6 * shown and shown < 4:
                shown += 1; print(f"  still {time.monotonic() - back:.1f} s after the return, {seen[1]} bytes\n{sockets()}", flush=True)
        print(f"leftover={leftover} away={away}: gap {result.get('gap', 0):.1f} s, download {result.get('end', 'never ended')} "
              f"{time.monotonic() - back:.1f} s after the return, other connection alive={alive} after {answered:.1f} s", flush=True)
        hotspot.close(); download.close()

for i in range(int(sys.argv[1])):
    for leftover in (False, True):
        try:
            once(leftover, 3)
        except Exception as e:
            print(f"leftover={leftover}: {type(e).__name__} {e}", flush=True); subprocess.run(["sudo", "ifconfig", "bridge100", "destroy"])
