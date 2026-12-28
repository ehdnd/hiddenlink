"""Temporary: what the user does while the app runs. The app of this build obeys links that a finger would otherwise press."""
import base64, importlib.util, json, os, subprocess, time, traceback, types
os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../iphone/app"))
spec = importlib.util.spec_from_file_location("tests", "Tests/test-server.py")
tests = importlib.util.module_from_spec(spec); spec.loader.exec_module(tests)
Tablet, eventually, receive = tests.Tablet, tests.eventually, tests.receive
PHONE = "app.hiddenlink.phone"

def run(*command, seconds=600):
    return subprocess.run(command, capture_output=True, text=True, timeout=seconds)

app = run("./build-sim.sh", seconds=900).stdout.strip().splitlines()[-1]
devices = json.loads(run("xcrun", "simctl", "list", "devices", "available", "-j").stdout)["devices"]
device = [d for r, ds in devices.items() if "iOS" in r for d in ds if d["name"].startswith("iPhone")][-1]["udid"]

def sim(verb, *arguments):
    result = run("xcrun", "simctl", verb, device, *arguments)
    if result.returncode:
        print("   simctl", verb, *arguments, "->", result.returncode, result.stderr.strip()[:300], flush=True)
    return result.stdout.strip()

def shot(name):
    path = f"/tmp/{name}.png"
    sim("io", "screenshot", path); run("sips", "-Z", "1100", path)
    data = base64.b64encode(open(path, "rb").read()).decode()
    print("@@SHOT", name + ".png"); print("\n".join(data[i:i + 1000] for i in range(0, len(data), 1000))); print("@@END", flush=True)

def do(what): sim("openurl", f"hiddenlink://do?{what}")

def works(tablet):
    connection = tablet.take()
    connection.sendall(b"\5\1\0")
    assert receive(connection, 2) == b"\5\0", "no greeting"
    connection.close()

def linked(tablet):
    seconds = eventually("24 connections", lambda: tablet.count() == 24, seconds=30)
    works(tablet)
    return f"24 connections after {seconds:.1f} s"

def silent(tablet, seconds=8):
    eventually("no connections", lambda: tablet.count() == 0, seconds=5)
    dials = len(tablet.dials)
    time.sleep(seconds)
    assert len(tablet.dials) == dials and tablet.count() == 0, f"{len(tablet.dials) - dials} new dials"
    return "nothing any more"

bad = 0
def step(name, action):
    global bad
    try:
        print("ok    ", name, "-", action(), flush=True)
    except Exception as error:
        bad += 1
        print("FAILED", name, "-", repr(error), flush=True); traceback.print_exc()

run("xcrun", "simctl", "boot", device); run("xcrun", "simctl", "bootstatus", device, "-b")
sim("install", app)
sim("spawn", "defaults", "write", "com.apple.launchservices.schemeapproval", "com.apple.CoreSimulator.CoreSimulatorBridge-->hiddenlink", PHONE)
sim("launch", PHONE); time.sleep(25); sim("terminate", PHONE); time.sleep(1)  # The first start is slow.
sim("launch", PHONE); time.sleep(4)
first, second = Tablet(), Tablet()
first.appear()

def ask():
    sim("openurl", first.link); time.sleep(6); shot("do-question")
    assert not first.dials, "dialed before the user said yes"
    return "asked, not dialed"
step("the link only asks", ask)
do("pair"); step("pairing turns everything on", lambda: linked(first)); time.sleep(1); shot("do-paired")
do("off"); step("the main switch turns it off", lambda: silent(first)); shot("do-off")
do("on"); step("and on again", lambda: linked(first))
do("unuse"); step("the switch of this link turns it off", lambda: silent(first)); shot("do-unused")
do("use"); step("and on again", lambda: linked(first))
do("code"); step("a new code does not matter here", lambda: (time.sleep(2), linked(first))[1])

sim("terminate", PHONE); step("the app has ended", lambda: silent(first, 2))
sim("launch", PHONE); step("it comes back by itself after a start", lambda: linked(first))

def background():
    sim("launch", "com.apple.Preferences"); time.sleep(3); shot("do-background")
    dials = len(first.dials)
    for _ in range(9):
        time.sleep(8); works(first)
    eventually("24 connections", lambda: first.count() == 24)
    assert len(first.dials) - dials <= 12, f"{len(first.dials) - dials} dials"
    sim("launch", PHONE); time.sleep(3)
    return f"75 s behind another app, {len(first.dials) - dials} dials for 9 used connections"
step("it goes on behind another app", background)

def repair():
    second.appear()
    sim("openurl", second.link); time.sleep(4); do("pair")
    text = linked(second)
    return text + ", the other tablet: " + silent(first)
step("another tablet takes over while it runs", repair)
do("window"); time.sleep(8); shot("do-window")
do("unpair"); step("unpairing ends it", lambda: silent(second)); shot("do-unpaired")
sim("terminate", PHONE); sim("launch", PHONE); step("and it stays forgotten", lambda: silent(second)); shot("do-forgotten")

folder = sim("get_app_container", PHONE, "data")
print("the log:"); print(open(folder + "/Documents/trial.log").read())
print("still saved:", sim("spawn", "defaults", "read", PHONE))
first.disappear(); second.disappear()
print("FAILED steps:", bad)
