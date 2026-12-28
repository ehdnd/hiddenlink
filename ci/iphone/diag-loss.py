"""Temporary: the radio goes away without a word, and comes back."""
import importlib.util, os, subprocess, time, traceback, types
os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../iphone/app"))
spec = importlib.util.spec_from_file_location("tests", "Tests/test-server.py")
tests = importlib.util.module_from_spec(spec); spec.loader.exec_module(tests)
tests.options = types.SimpleNamespace(target_ip=tests.own_address(), picture=None, server=None, code="123456", phone=True)
tablet = tests.tablet = tests.Tablet()
phone = tests.phone = tests.Phone("build/hiddenlink-cli --port 7896 --code 123456 --egress any --tablet {tablet}", tablet)
begin = time.monotonic()

def note(text): print(f"{time.monotonic() - begin:7.1f} s  {text}", flush=True)

def filter(rules):
    result = subprocess.run(["sudo", "pfctl", "-E", "-f", "-"], input=rules, capture_output=True, text=True)
    if result.returncode: note(f"pfctl: {result.returncode} {result.stderr.strip()[-300:]}")
    subprocess.run(["sudo", "pfctl", "-F", "states"], capture_output=True)

def vanish():
    port = tablet.listener.getsockname()[1]
    filter(f"block drop quick proto tcp from any port {port} to any\nblock drop quick proto tcp from any to any port {port}\n")

def wait(what, is_true, seconds):
    try:
        note(f"{what}: {tests.eventually(what, is_true, seconds):.1f} s")
        return True
    except AssertionError as error:
        note(f"FAILED {error}; the phone says {[l for l in phone.lines if ' tablet=' in l][-1:]}")

try:
    tablet.appear()
    wait("24 connections", lambda: tablet.count() == 24, 40)
    for name_is_visible, seconds in ((True, 70), (False, 70), (False, 20), (False, 180)):
        note(f"---- the radio vanishes for {seconds} s, the name is {'visible' if name_is_visible else 'gone'}")
        if not name_is_visible and tablet.name.poll() is None: tablet.hide(); time.sleep(2)
        tunnel = tests.open_tunnel(tests.options.target_ip, tests.TcpTarget(tests.echo).port)
        tunnel.sendall(b"hello"); assert tests.receive(tunnel, 5) == b"hello"
        wait("24 connections", lambda: tablet.count() == 24, 10)
        old = list(tablet.spares)
        vanish(); gone = time.monotonic()
        if seconds > 30:
            wait("the phone notices", lambda: phone.says("airdrop=connecting"), 65)
            wait("the tablet counts as absent", lambda: phone.says("tablet=absent"), 10)
        time.sleep(max(0, seconds - (time.monotonic() - gone)))
        note(f"the phone says {[l.split(' cellular')[0] + ' ... ' + l[l.index('tablet='):] for l in phone.lines if ' tablet=' in l][-1]}")
        filter("pass all no state\n"); note("the radio is back")
        if seconds > 165:
            note(f"the phone does nothing: {not wait('it finds the old place by itself', lambda: set(tablet.spares) - set(old), 10)}")
            tablet.name = subprocess.Popen(tablet.name.args, stdout=subprocess.DEVNULL); note("the same name is back")
        # What the phone closed meanwhile never arrived here. The tablet's keepalive would find out; here the test forgets.
        with tablet.arrived: known = set(tablet.spares)
        if seconds > 30:
            wait("24 new connections", lambda: tablet.count() and len(set(tablet.spares) - set(old)) >= 24, 40)
            with tablet.arrived:
                for spare in set(tablet.spares) & set(old): tablet.spares.remove(spare); spare.close()
        else:
            time.sleep(3)
            note(f"{len(set(tablet.spares) & set(old))} of the 24 old connections are still there")
        wait("the phone tells its user", lambda: phone.says("airdrop=open"), 15)
        used = tests.open_tunnel(tests.options.target_ip, tests.TcpTarget(tests.echo).port)
        used.sendall(b"again"); assert tests.receive(used, 5) == b"again"; used.close()
        if seconds < 30:
            tunnel.sendall(b"still"); assert tests.receive(tunnel, 5) == b"still"; note("and the old tunnel still works")
        tunnel.close()
        note("a tunnel works again")
except Exception:
    traceback.print_exc()
phone.stop()
tablet.disappear()
