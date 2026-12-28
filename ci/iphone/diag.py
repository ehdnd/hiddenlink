"""Temporary: the tablet of the test lives at a link-local address, as the real one does."""
import json, os, re, signal, subprocess, sys, time
os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../iphone/app"))
PHONE = "app.hiddenlink.phone"

def run(*command, seconds=600):
    return subprocess.run(command, capture_output=True, text=True, timeout=seconds).stdout

def test(name, command, **more):
    print(f"==== {name} {time.strftime('%T')}", flush=True)
    with open("/tmp/test.log", "w") as log:
        program = subprocess.Popen([sys.executable, "Tests/test-server.py", "--code", "123456", "--phone", command],
                                   stdout=log, stderr=log, env=dict(os.environ, **more), start_new_session=True)
        try:
            program.wait(500)
        except subprocess.TimeoutExpired:
            print("too long")
        try:
            os.killpg(program.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    lines = open("/tmp/test.log").read().splitlines()
    print("\n".join(line[:260] for line in lines if not line.startswith("ok ")), flush=True)

interface = ""
for line in run("ifconfig", "-a").splitlines():
    if found := re.match(r"(\w+): flags=\S+", line):
        interface = found[1]
    elif "inet6 fe80" in line:
        print("link-local address on", interface)
if sys.argv[1] == "server":
    cli = "build/hiddenlink-cli --port 7896 --code 123456 --egress any --tablet {tablet}"
    test("short", cli, HL_QUICK="1")
    test("short, the address without its interface", cli, HL_QUICK="1", HL_STRIP="1")
    test("all", cli)
else:
    app = run("./build-sim.sh", seconds=900).strip().splitlines()[-1]
    devices = json.loads(run("xcrun", "simctl", "list", "devices", "available", "-j"))["devices"]
    device = [d for r, ds in devices.items() if "iOS" in r for d in ds if d["name"].startswith("iPhone")][-1]["udid"]
    run("xcrun", "simctl", "boot", device); run("xcrun", "simctl", "bootstatus", device, "-b")
    run("xcrun", "simctl", "install", device, app)
    run("xcrun", "simctl", "launch", device, PHONE); time.sleep(20); run("xcrun", "simctl", "terminate", device, PHONE)
    test("all", f"xcrun simctl launch {device} {PHONE} -autostart -window -egress any -port 7890 -code 123456 -tablet {{tablet}}")
    folder = run("xcrun", "simctl", "get_app_container", device, PHONE, "data").strip()
    print(open(folder + "/Documents/trial.log").read())
