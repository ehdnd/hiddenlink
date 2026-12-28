"""Temporary: four ways to look at the tablet's key, many times the beginning of the tests, then all of them."""
import json, os, signal, subprocess, sys, time
os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../iphone/app"))
KEY, QUEUE = {"1": ("handshake", "own"), "2": ("handshake", "server"), "3": ("trust", "own"), "4": ("trust", "server")}[sys.argv[1]]
PHONE = "app.hiddenlink.phone"

def run(*command, seconds=300, **more):
    try:
        return subprocess.run(command, capture_output=True, text=True, timeout=seconds, **more).stdout
    except subprocess.TimeoutExpired:
        return "TIMEOUT"

app = run("./build-sim.sh", seconds=900).strip().splitlines()[-1]
devices = json.loads(run("xcrun", "simctl", "list", "devices", "available", "-j"))["devices"]
device = [d for r, ds in devices.items() if "iOS" in r for d in ds if d["name"].startswith("iPhone")][-1]["udid"]
environment = dict(os.environ, SIMCTL_CHILD_HL_KEY=KEY, SIMCTL_CHILD_HL_QUEUE=QUEUE)
print(f"==== key of the {KEY}, {QUEUE} queue", flush=True)

def test(name, quick, before):
    environment["HL_QUICK"] = "1" if quick else ""
    with open("/tmp/test.log", "w") as log:
        program = subprocess.Popen([sys.executable, "Tests/test-server.py", "--code", "123456", "--phone",
                                    f"xcrun simctl launch {device} {PHONE} -autostart -window -egress any -port 7890 -code 123456 -tablet {{tablet}}"],
                                   stdout=log, stderr=log, env=environment, start_new_session=True)
        try:
            program.wait(900)
        except subprocess.TimeoutExpired:
            log.write("\nthe test took too long")
        try:  # A test that fails leaves its dns-sd behind.
            os.killpg(program.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    lines = open("/tmp/test.log").read().splitlines()
    folder = run("xcrun", "simctl", "get_app_container", device, PHONE, "data").strip()
    try:
        diary = open(folder + "/Documents/trial.log").read()
    except OSError as error:
        diary = repr(error)
    new = diary[len(before):].splitlines()
    print(f"-- {name} {time.strftime('%T')}: {lines[-1]}; not ours {sum('NOTOURS' in l for l in new)}; stopped {[l for l in new if '멈춰' in l]}", flush=True)
    failed = [l for l in lines if l.startswith(("FAILED", "AssertionError", "TimeoutError", "EOFError", "ConnectionResetError"))]
    if failed:
        print("\n".join(l[:300] for l in failed[:12]))
        print("   the phone's log:\n" + "\n".join("   " + l[:260] for l in new[:60]))
        print("   crashes:", run("bash", "-c", "ls ~/Library/Logs/DiagnosticReports | grep -i hidden | tail -3"), flush=True)
    else:
        print("\n".join("   " + l[:200] for l in new if "NOTOURS" in l or "END call" in l)[:900], flush=True)
    run("xcrun", "simctl", "terminate", device, PHONE)
    return diary

for fresh in 1, 2, 3:
    run("xcrun", "simctl", "shutdown", device); run("xcrun", "simctl", "erase", device)
    run("xcrun", "simctl", "boot", device); run("xcrun", "simctl", "bootstatus", device, "-b")
    run("xcrun", "simctl", "install", device, app)
    diary = ""
    for number in range(4):
        diary = test(f"device {fresh}, beginning {number + 1}", True, diary)
    if fresh == 3:
        test("all tests", False, diary)
