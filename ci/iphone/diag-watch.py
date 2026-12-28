"""Temporary: asks the app in the simulator for its greeting all the time. When its server queue does not answer, look where it is."""
import re, socket, subprocess, sys, time

def run(*command, seconds=60):
    try:
        return subprocess.run(command, capture_output=True, text=True, timeout=seconds).stdout
    except Exception as error:
        return repr(error)

def stacks(path, words):
    """The threads of the sample that have one of these words in them."""
    try:
        text = open(path).read()
    except OSError as error:
        return repr(error)
    text = text.split("Binary Images:")[0]
    threads = re.split(r"\n(?=    \d+ Thread_)", text)
    return "\n".join("\n".join(line[:210] for line in thread.splitlines()[:70]) for thread in threads if any(word in thread for word in words))

device, count = sys.argv[1], 0
while True:
    time.sleep(0.4)
    start = time.monotonic()
    try:
        with socket.create_connection(("127.0.0.1", 7890), timeout=3) as connection:
            connection.sendall(b"\5\1\2")
            connection.recv(2)
        continue
    except ConnectionError:
        continue
    except OSError:
        pass
    count += 1
    if count > 3:
        continue
    print(f"@@STALL {count} at {time.strftime('%H:%M:%S')}", flush=True)
    app = run("pgrep", "-x", "HiddenLink").split()
    trust = run("pgrep", "-f", "CoreSimulator.*trustd").split()
    print("app", app, "trustd", trust)
    if app:
        run("sample", app[0], "2", "10", "-file", f"/tmp/app-{count}.txt")
        print(stacks(f"/tmp/app-{count}.txt", ["app.hiddenlink.server", "AirLink", "SocksServer"]))
    for pid in trust[:2]:
        run("sample", pid, "2", "10", "-file", f"/tmp/trust-{count}-{pid}.txt")
        print(f"-- trustd {pid}\n" + stacks(f"/tmp/trust-{count}-{pid}.txt", ["Sec", "sqlite", "xpc"])[:9000])
    while True:
        try:
            with socket.create_connection(("127.0.0.1", 7890), timeout=3) as connection:
                connection.sendall(b"\5\1\2")
                connection.recv(2)
            break
        except OSError:
            time.sleep(0.3)
            if time.monotonic() - start > 150:
                break
    print(f"@@STALL {count} lasted {time.monotonic() - start:.0f} s", flush=True)
    print(run("xcrun", "simctl", "spawn", device, "log", "show", "--last", "3m", "--style", "compact", "--predicate", 'process == "trustd"')[-9000:], flush=True)
