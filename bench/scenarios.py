"""The scenarios of the bench. run.sh starts this in the namespace tab: every socket opened here is an app's."""

import argparse
import asyncio
import collections
import contextlib
import hashlib
import http.client
import json
import os
import re
import signal
import socket
import struct
import subprocess
import sys
import threading
import time

import inet
from fakeapp import FakeApp, start_as_app
from inet import BURST, COUNT, ECHO, HOLD, MEGABYTE, PATTERN, SECOND, UDP_ECHO, WEB

HERE = os.path.dirname(os.path.abspath(__file__))
PHONE_SERVER = os.path.join(HERE, "..", "iphone", "hiddenlink.py")
CODE = "246810"
CELLULAR = {"pdp_ip0": "10.64.0.2", "pdp_ip1": "10.64.1.2", "pdp_ip2": "2001:db8:64::2", "pdp_ip3": "10.64.3.2"}


# ---------------------------------------------------------------- report


results = collections.Counter()
printing = threading.Lock()


def report(result, text, detail):
    with printing:
        results[result] += 1
        print("%s  %s%s" % (result, text, "  [%s]" % detail if detail else ""), flush=True)


@contextlib.contextmanager
def check(text):
    """One line of the report: PASS unless the block raises. Notes that the block takes are printed behind it."""
    notes = []
    try:
        yield notes.append
    except Exception as error:
        report("FAIL", text, "; ".join([*notes, "%s: %s" % (type(error).__name__, error)]))
    else:
        report("PASS", text, "; ".join(notes))


def expect(actual, wanted):
    assert actual == wanted, "%s instead of %s" % (actual, wanted)


def in_parallel(*scenarios):
    """Each scenario is a function and its argument."""

    def run(scenario, argument):
        try:
            scenario(argument)
        except Exception as error:
            report("FAIL", scenario.__name__, "%s: %s" % (type(error).__name__, error))

    threads = [threading.Thread(target=run, args=scenario) for scenario in scenarios]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()


# ---------------------------------------------------------------- devices


def sh(command):
    done = subprocess.run(command.split(), capture_output=True, text=True)
    assert done.returncode == 0, "%s: %s" % (command, done.stderr.strip())
    return done.stdout


class Bench:
    """Starts programs and stops what is left of them at the end."""

    def __init__(self, options):
        self.options = options
        self.processes = []
        self.apps = []
        os.makedirs(self.path("home/Documents"))

    def path(self, name):
        return os.path.join(self.options.work, name)

    def start(self, namespace, log, *command):
        with open(self.path(log), "ab") as output:
            process = subprocess.Popen(
                ["ip", "netns", "exec", namespace, *command],
                stdin=subprocess.DEVNULL,
                stdout=output,
                stderr=output,
                env={**os.environ, "HOME": self.path("home")},
            )
        self.processes.append(process)
        return process

    def wait_for_log(self, log, text):
        for _ in range(200):
            with open(self.path(log)) as file:
                if text in file.read():
                    return
            time.sleep(0.05)
        raise AssertionError("%s does not say %r" % (log, text))

    def phone(self, port, interface):
        """hiddenlink.py on the iPhone."""
        arguments = ["--port", str(port), "--code", CODE, "--egress", interface, "--verbose"]
        return self.start("ios", "phone-%d.log" % port, sys.executable, PHONE_SERVER, *arguments)

    def app(self, number):
        app = FakeApp(self.options.engine, self.path("engine-%d.log" % number), number)
        self.apps.append(app)
        return app

    def tunnel(self, number, port, address=""):
        """An app that is looking for the proxy on this port and has a tun already."""
        app = self.app(number)
        app.config(port, CODE, address)
        app.nets("192.168.49.1")
        app.establish()
        return app

    def close(self):
        for app in self.apps:
            app.stop()
        for process in self.processes:
            process.terminate()
        for process in self.processes:
            try:
                process.wait(3)
            except subprocess.TimeoutExpired:
                process.kill()


def stray_packets():
    """Packets on the Wi-Fi that should not be there, as counted on the tablet and on the iPhone (see topo.sh)."""
    counts = []
    for namespace in ("tab", "ios"):
        rules = sh("ip netns exec %s iptables -vS stray" % namespace)
        counts.append(int(re.search(r"-A stray -c (\d+)", rules).group(1)))
    return counts


class Tablet:
    """What apps on the tablet do. They use the main tunnel, or the one of another FakeApp."""

    def __init__(self, app):
        self.app = app

    def socket(self, kind, timeout=10):
        sock = socket.socket(socket.AF_INET, kind)
        sock.settimeout(timeout)
        if self.app.tun != "tun0":
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, self.app.tun.encode())
        return sock

    def connect(self, address, timeout=10):
        sock = self.socket(socket.SOCK_STREAM, timeout)
        try:
            sock.connect(address)
        except BaseException:
            sock.close()
            raise
        return sock

    @contextlib.contextmanager
    def web(self, timeout=10):
        connection = http.client.HTTPConnection(WEB)
        connection.sock = self.connect((WEB, 80), timeout)
        with contextlib.closing(connection):
            yield connection

    def get(self, path, timeout=10):
        with self.web(timeout) as connection:
            connection.request("GET", path)
            return connection.getresponse().read()

    def download(self, megabytes, timeout=30):
        """Mbit/s of a download with the right checksum."""
        data = bytearray(megabytes * MEGABYTE)
        started, position = time.monotonic(), 0
        with self.web(timeout) as connection, memoryview(data) as view:
            connection.request("GET", "/bulk/%d" % megabytes)
            response = connection.getresponse()
            while position < len(data):
                count = response.readinto(view[position:])
                assert count, "cut off after %d bytes" % position
                position += count
        seconds = time.monotonic() - started
        assert hashlib.sha256(data).hexdigest() == inet.digest(megabytes), "wrong checksum"
        return len(data) * 8 / 1e6 / seconds

    def upload(self, megabytes):
        """Mbit/s of an upload that arrived with the right checksum."""
        with self.web(30) as connection:
            started = time.monotonic()
            size = str(megabytes * MEGABYTE)
            connection.request("POST", "/", inet.blocks(megabytes), {"Content-Length": size})
            received = connection.getresponse().read().decode()
            seconds = time.monotonic() - started
        assert received == inet.digest(megabytes), "wrong checksum"
        return megabytes * MEGABYTE * 8 / 1e6 / seconds

    def dns(self, name, tcp=False, timeout=10):
        """(reply code, truncated, addresses) from the resolver of the tunnel."""
        labels = b"".join(bytes([len(label)]) + label.encode() for label in name.split("."))
        query = os.urandom(2) + struct.pack(">HHHHH", 0x0100, 1, 0, 0, 0) + labels + b"\0" + struct.pack(">HH", 1, 1)
        if tcp:
            with self.connect((self.app.dns, 53), timeout) as sock, sock.makefile("rb") as stream:
                sock.sendall(struct.pack(">H", len(query)) + query)
                reply = stream.read(struct.unpack(">H", stream.read(2))[0])
        else:
            with self.socket(socket.SOCK_DGRAM, timeout) as sock:
                sock.connect((self.app.dns, 53))
                sock.send(query)
                reply = sock.recv(65535)
        assert reply[:2] == query[:2] and reply[12 : len(query)] == query[12:], "not the reply to this query"
        flags, _, count = struct.unpack(">HHH", reply[2:8])
        records = [reply[len(query) + 16 * n :][12:16] for n in range(count)]
        return flags & 15, bool(flags & 0x0200), [socket.inet_ntoa(record) for record in records]

    def udp_echo(self, sockets=5):
        """Several sockets, each talking to three destinations. Returns the address the internet saw."""
        seen = {}
        with contextlib.ExitStack() as stack:
            for number in range(sockets):
                sock = stack.enter_context(self.socket(socket.SOCK_DGRAM, 5))
                sock.bind(("", 0))
                expected = {address: os.urandom(1200) for address in UDP_ECHO}
                for address, data in expected.items():
                    sock.sendto(data, address)
                for _ in UDP_ECHO:
                    reply, source = sock.recvfrom(65535)
                    outside, _, data = reply.partition(b"|")
                    assert data == expected.pop(source), "wrong data or wrong source %s" % (source,)
                    seen.setdefault(number, set()).add(outside.decode())
        assert all(len(outside) == 1 for outside in seen.values()), "one socket became several: %s" % seen
        outside = set().union(*seen.values())
        assert len(outside) == sockets, "several sockets became one: %s" % seen
        (host,) = {address.rpartition(":")[0] for address in outside}
        return host

    def udp_stream(self, count, megabits):
        """Send 1200-byte datagrams to an echo server at a fixed rate. Returns (percent that came back, median ms)."""
        times = []
        with self.socket(socket.SOCK_DGRAM, 2) as sock:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 * MEGABYTE)
            sock.connect(UDP_ECHO[0])

            def receive():
                with contextlib.suppress(TimeoutError):
                    while len(times) < count:
                        data = sock.recv(65535).partition(b"|")[2]
                        times.append(time.monotonic() - struct.unpack(">d", data[:8])[0])

            receiver = threading.Thread(target=receive)
            receiver.start()
            started = time.monotonic()
            for number in range(count):
                time.sleep(max(0, started + number * 1200 * 8 / 1e6 / megabits - time.monotonic()))
                sock.send(struct.pack(">d", time.monotonic()) + bytes(1192))
            receiver.join()
        assert times, "nothing came back"
        return 100 * len(times) / count, sorted(times)[len(times) // 2] * 1000


# ---------------------------------------------------------------- scenarios


def baseline():
    with check("a  without the tunnel the tablet has no internet") as note:
        for address in ((WEB, 80), ("1.1.1.1", 53)):
            try:
                socket.create_connection(address, 3).close()
            except OSError as error:
                assert error.errno == 101, error
                note("%s: %s" % (address[0], error.strerror))
            else:
                raise AssertionError("%s is reachable" % (address,))
    with check("a  the meters on the Wi-Fi notice stray packets"):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.sendto(b"stray", ("192.168.49.50", 9))  # the iPhone answers with an ICMP error
        with contextlib.suppress(ConnectionRefusedError):
            socket.create_connection(("192.168.49.50", 7890), 3)  # an app that goes around the VPN
        time.sleep(0.1)
        expect(stray_packets(), [2, 1])
        for namespace in ("tab", "ios"):
            sh("ip netns exec %s iptables -Z" % namespace)
        expect(stray_packets(), [0, 0])


def discovery(bench, app):
    """Returns the iPhone server."""
    with check("b  the engine searches while there is no iPhone server"):
        app.config(7890, CODE)
        app.nets("192.168.49.1")
        app.wait(5, state="searching")
        time.sleep(1)
        expect(app.state["state"], "searching")
    phone = bench.phone(7890, "pdp_ip0")
    with check("b  the search finds the iPhone") as note:
        note("up %.1f s after its server was started" % app.wait(10, state="up", addr="192.168.49.50:7890"))
        app.wait(5, udp="uot")
        note("DNS probe %s ms" % app.state["rtt_ms"])
    with check("b  the internet sees only the cellular address") as note:
        app.establish()
        apps = Tablet(app)
        expect(apps.get("/"), b"hello 10.64.0.2")
        peers = json.loads(apps.get("/peers"))
        expect(peers, ["10.64.0.2"])
        note(", ".join(peers))
    return phone


def transfers(app):
    apps = Tablet(app)
    with check("c  small pages") as note:
        started = time.monotonic()
        for _ in range(50):
            expect(apps.get("/"), b"hello 10.64.0.2")
        note("%.1f ms each" % ((time.monotonic() - started) * 20))
    with check("c  200 MB download, checksum right") as note:
        note("%d Mbit/s" % apps.download(200))
    with check("c  100 MB upload, checksum right") as note:
        note("%d Mbit/s" % apps.upload(100))
    with check("c  the engine's statistics count them") as note:
        time.sleep(1.5)
        note("down %(down)d, up %(up)d" % app.stats)
        assert app.stats["down"] >= 200 * MEGABYTE and app.stats["up"] >= 100 * MEGABYTE


def dns(app):
    apps = Tablet(app)
    for tcp in (False, True):
        with check("d  DNS over %s" % ("TCP" if tcp else "UDP")) as note:
            started = time.monotonic()
            expect(apps.dns("example.test", tcp), (0, False, [WEB]))
            expect(apps.dns("second.example.test", tcp), (0, False, [SECOND]))
            note("%.1f ms each" % ((time.monotonic() - started) * 500))
    with check("d  a name that does not exist"):
        expect(apps.dns("nothere.test"), (3, False, []))
    with check("d  a long answer: truncated over UDP, complete over TCP"):
        code, truncated, addresses = apps.dns("big.example.test")
        assert code == 0 and (truncated or len(addresses) == 100), (code, truncated, addresses)
        code, truncated, addresses = apps.dns("big.example.test", tcp=True)
        assert (code, truncated, len(addresses)) == (0, False, 100), (code, truncated, addresses)
    with check("d  no DNS over TLS: port 853 is refused at once") as note:
        note(refused_quickly(apps, (app.dns, 853)))


def udp(app):
    apps = Tablet(app)
    with check("e  UDP: 5 sockets with 3 destinations each, 1200 bytes, right source addresses"):
        expect(apps.udp_echo(), "10.64.0.2")
    with check("e  UDP at 50 Mbit/s each way") as note:
        percent, median = apps.udp_stream(10000, 50)
        note("%.1f %% came back, median %.1f ms" % (percent, median))
        assert percent > 95


def refused_quickly(apps, address):
    started = time.monotonic()
    try:
        apps.connect(address, 2).close()
    except ConnectionError:  # a timeout is no ConnectionError
        return "%d ms" % ((time.monotonic() - started) * 1000)
    raise AssertionError("%s:%d accepts connections" % address)


def tcp(app):
    apps = Tablet(app)

    async def echo(number):
        reader, writer = await asyncio.open_connection(WEB, ECHO)
        text = b"connection %d " % number * 1000
        writer.write(text)
        writer.write_eof()
        assert await reader.read() == text, "wrong data"
        writer.close()

    async def slow_reader(_):
        reader, writer = await asyncio.open_connection(WEB, BURST)
        await asyncio.sleep(1)
        data = await reader.read()
        assert data == PATTERN, "%d bytes of %d" % (len(data), len(PATTERN))
        writer.close()

    async def many(connection, count):
        await asyncio.wait_for(asyncio.gather(*map(connection, range(count))), 20)

    with check("f  300 connections at once") as note:
        started = time.monotonic()
        asyncio.run(many(echo, 300))
        note("all done after %.2f s" % (time.monotonic() - started))
    with check("f  the server closes long before the client has read everything: nothing is cut off"):
        asyncio.run(many(slow_reader, 50))
    with check("f  refused, unreachable and Wi-Fi neighbours fail quickly") as note:
        for address in ((WEB, 81), ("203.0.113.99", 80), ("192.168.49.77", 80), ("192.168.49.50", 7890)):
            note("%s:%d %s" % (*address, refused_quickly(apps, address)))
    with check("f  half-close: the server answers after the client has finished"):
        with apps.connect((WEB, COUNT)) as sock, sock.makefile("rb") as stream:
            sock.sendall(bytes(500000))
            sock.shutdown(socket.SHUT_WR)
            expect(stream.read(), b"500000 bytes")


def wrong_code(bench):
    app = bench.app(1)
    with check("g  wrong pairing code") as note:
        app.config(7890, "000000")
        app.nets("192.168.49.1")
        note("auth_failed after %.1f s" % app.wait(10, state="auth_failed", addr="192.168.49.50:7890"))
    with check("g  the right code") as note:
        app.config(7890, CODE)
        note("up after %.1f s" % app.wait(10, state="up"))
    with check("g  no code yet") as note:
        app.config(7890, "")
        note("auth_failed after %.1f s" % app.wait(10, state="auth_failed"))
    with check("g  the engine exits when the app is gone"):
        app.control.shutdown(socket.SHUT_RDWR)
        app.process.wait(5)


def broken_cellular(bench):
    """On its own cellular interface, so that the other scenarios do not notice."""
    bench.phone(7891, "pdp_ip1")
    app = bench.tunnel(2, 7891)
    apps = Tablet(app)
    app.wait(15, state="up", udp="uot")
    with check("d  resolvers down: SERVFAIL instead of silence") as note:
        rule = "ip netns exec net iptables %s INPUT -i wan1 -p %s --dport 53 -j DROP"
        for protocol in ("udp", "tcp"):
            sh(rule % ("-A", protocol))
        try:
            started = time.monotonic()
            code, _, _ = apps.dns("example.test", timeout=15)
            note("after %.1f s" % (time.monotonic() - started))
            expect(code, 2)
            assert time.monotonic() - started < 8
        finally:
            for protocol in ("udp", "tcp"):
                sh(rule % ("-D", protocol))
    with check("d  resolvers back") as note:
        started = time.monotonic()
        while apps.dns("example.test")[0] != 0:
            assert time.monotonic() - started < 20
            time.sleep(0.2)
        note("after %.1f s" % (time.monotonic() - started))
        app.wait(15, state="up")
    with check("i  cellular down") as note:
        sh("ip -n ios link set pdp_ip1 down")
        started = time.monotonic()
        with contextlib.suppress(OSError):
            apps.get("/")
        app.wait(70, state="no_internet")
        note("no_internet after %.1f s" % (time.monotonic() - started))
    with check("i  cellular up again") as note:
        sh("ip -n ios link set pdp_ip1 up")
        sh("ip -n ios route add default via 10.64.1.1 dev pdp_ip1 metric 101")
        note("up after %.1f s" % app.wait(20, state="up"))
        expect(apps.get("/"), b"hello 10.64.1.2")


def frozen_app(bench):
    """iOS freezes an app soon after the screen is locked: its connections stay open, but nobody answers."""
    phone = bench.phone(7896, "pdp_ip0")
    app = bench.tunnel(6, 7896)
    apps = Tablet(app)
    app.wait(15, state="up", udp="uot")
    with check("h  the iPhone app is frozen for 15 s") as note:
        started = time.monotonic()
        phone.send_signal(signal.SIGSTOP)
        try:
            with contextlib.suppress(OSError):
                apps.get("/")
            app.wait(15, state="searching")
            note("noticed after %.1f s" % (time.monotonic() - started))
            time.sleep(max(0, started + 15 - time.monotonic()))
        finally:
            phone.send_signal(signal.SIGCONT)
        note("up %.1f s after it is back" % app.wait(15, state="up"))
        expect(apps.get("/"), b"hello 10.64.0.2")


def slow_link(bench):
    """40 ms round trip and 1 % loss each way on the cellular side."""
    bench.start("net", "lossylink.log", sys.executable, os.path.join(HERE, "lossylink.py"), "20", "1")
    bench.wait_for_log("lossylink.log", "ready")
    bench.phone(7894, "pdp_ip3")
    app = bench.tunnel(4, 7894)
    apps = Tablet(app)
    app.wait(15, state="up", udp="uot")
    with check("l  40 ms and 1 % loss on cellular: transfers") as note:
        note("DNS probe %s ms" % app.state["rtt_ms"])
        note("4 MB down at %.1f Mbit/s" % apps.download(4))
        note("2 MB up at %.1f Mbit/s" % apps.upload(2))
    with check("l  40 ms and 1 % loss on cellular: UDP") as note:
        percent, median = apps.udp_stream(1000, 5)
        note("%.1f %% came back, median %.0f ms" % (percent, median))
        assert percent > 94 and 40 <= median < 80


def ipv6_only(bench):
    text = "m  IPv6-only carrier: IPv4 goes through NAT64"
    if "pdp_ip2" not in sh("ip -n ios -o link"):
        report("SKIP", text, "this kernel has no IPv6")
        return
    bench.phone(7895, "pdp_ip2")
    app = bench.tunnel(5, 7895)
    apps = Tablet(app)
    with check(text):
        app.wait(15, state="up", udp="uot")
        expect(apps.get("/"), b"hello 2001:db8:64::2")
        expect(apps.udp_echo(), "2001:db8:64::2")


def third_party(bench):
    if not bench.options.sing_box:
        report("SKIP", "j  third-party iPhone proxy", "no sing-box given")
        return
    inbound = {"type": "mixed", "listen": "0.0.0.0", "listen_port": 7893}
    outbound = {"type": "direct", "bind_interface": "pdp_ip0"}
    config = bench.path("singbox-phone.json")
    with open(config, "w") as file:
        json.dump({"inbounds": [inbound], "outbounds": [outbound]}, file)
    bench.start("ios", "singbox-phone.log", bench.options.sing_box, "run", "-c", config)
    app = bench.tunnel(3, 7893)
    apps = Tablet(app)
    with check("j  a third-party iPhone proxy without login (sing-box)") as note:
        note("up after %.1f s" % app.wait(15, state="up"))
        app.wait(10, udp="uot")
        note("%d Mbit/s down" % apps.download(50))
        expect(apps.dns("example.test"), (0, False, [WEB]))
        expect(apps.udp_echo(), "10.64.0.2")


def reference_client(bench):
    """The iPhone server against another implementation of the protocol than our engine."""
    text = "n  sing-box as client of our iPhone server"
    if not bench.options.sing_box:
        report("SKIP", text, "no sing-box given")
        return
    inbound = {"type": "mixed", "listen": "127.0.0.1", "listen_port": 1080}
    outbound = {
        "type": "socks",
        "server": "192.168.49.50",
        "server_port": 7890,
        "username": "tab",
        "password": CODE,
        "bind_interface": "ap0",
        "udp_over_tcp": {"enabled": True, "version": 2},
    }
    with open(bench.path("singbox-tablet.json"), "w+") as config, open(bench.path("singbox-tablet.log"), "w") as log:
        json.dump({"inbounds": [inbound], "outbounds": [outbound]}, config)
        config.seek(0)
        process = start_as_app(bench.options.sing_box, "run", "-c", "stdin", stdin=config, stdout=log, stderr=log)
    bench.processes.append(process)
    bench.wait_for_log("singbox-tablet.log", "started at")

    def socks(command, host, port):
        """A SOCKS5 connection to sing-box and the address from its reply."""
        sock = socket.create_connection(("127.0.0.1", 1080), 10)
        sock.sendall(b"\x05\x01\x00" + bytes([5, command, 0, 1]) + socket.inet_aton(host) + struct.pack(">H", port))
        reply = b""
        while len(reply) < 12:
            reply += sock.recv(12 - len(reply))
        assert reply[:4] == b"\x05\x00\x05\x00", reply
        return sock, ("127.0.0.1", struct.unpack(">H", reply[-2:])[0])

    with check(text) as note:
        sock, _ = socks(1, WEB, ECHO)
        with sock, sock.makefile("rb") as stream:
            sock.sendall(b"over TCP")
            assert stream.read(8) == b"over TCP"
        note("CONNECT")
        control, relay = socks(3, "0.0.0.0", 0)
        with control, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as datagrams:
            datagrams.settimeout(5)
            for host, port in UDP_ECHO:
                head = b"\0\0\0\x01" + socket.inet_aton(host) + struct.pack(">H", port)
                datagrams.sendto(head + b"x" * 1200, relay)
                reply = datagrams.recv(65535)
                assert reply.startswith(head + b"10.64.0.2:") and reply.endswith(b"|" + b"x" * 1200), reply[:40]
        note("UDP over TCP")


def recovery(bench, app, phone):
    apps = Tablet(app)

    def back(note):
        """Reload a page until it works again."""
        started = time.monotonic()
        while True:
            try:
                expect(apps.get("/", timeout=3), b"hello 10.64.0.2")
                break
            except OSError:
                seconds = time.monotonic() - started
                assert not app.gone and seconds < 40, "no page after %d s, the engine says %s" % (seconds, app.state)
                time.sleep(0.2)
        note("page loads after %.1f s" % (time.monotonic() - started))
        app.wait(10, state="up")

    def move_phone(address):
        sh("ip -n ios addr flush dev en0")
        sh("ip -n ios addr add %s/24 dev en0" % address)
        sh("ip -n ios route add default via %s.1 dev en0" % address.rpartition(".")[0])

    with check("h  the iPhone leaves the Wi-Fi, forgets its connections and returns") as note:
        waiting = [apps.connect((WEB, HOLD)) for _ in range(300)]
        for sock in waiting[::2]:
            sock.shutdown(socket.SHUT_WR)
        time.sleep(0.5)
        phone_address = app.state["addr"].partition(":")[0]
        sh("ip -n ios addr flush dev en0")
        sh("ip netns exec ios ss --kill --tcp state connected sport = :7890")  # nobody hears of that
        with contextlib.suppress(OSError):
            apps.get("/", timeout=6)  # traffic makes the engine look at once
        app.wait(10, state="searching")
        rule = "ip netns exec ios iptables %s OUTPUT -p tcp --tcp-flags RST RST -j DROP"
        sh(rule % "-I")  # the first answers get lost
        move_phone(phone_address)
        back(note)
        sh(rule % "-D")
        started = time.monotonic()
        for sock in waiting:
            with sock, contextlib.suppress(ConnectionResetError):
                raise AssertionError("got %r" % sock.recv(1))
        note("apps that wait for data know after %.1f s" % (time.monotonic() - started))
    with check("h  the iPhone gets another address") as note:
        move_phone("192.168.49.77")
        back(note)
        expect(app.state["addr"], "192.168.49.77:7890")
    with check("h  the iPhone server restarts") as note:
        phone.terminate()
        phone.wait()
        time.sleep(1)
        bench.phone(7890, "pdp_ip0")
        back(note)
    with check("h  the tablet's access point is off, then has another subnet") as note:
        sh("ip addr flush dev ap0")
        app.nets()
        app.wait(5, state="idle")
        sh("ip addr add 192.168.137.1/24 dev ap0")
        app.nets("192.168.137.1")
        move_phone("192.168.137.23")
        back(note)
        expect(app.state["addr"], "192.168.137.23:7890")


def leaks(app):
    with check("k  nothing but proxy connections on the Wi-Fi, in all of the above") as note:
        tablet, phone = stray_packets()
        note("stray packets: tablet %d, iPhone %d" % (tablet, phone))
        assert tablet == phone == 0
    with check("k  the internet has seen nothing but cellular addresses") as note:
        peers = json.loads(Tablet(app).get("/peers"))
        note(", ".join(peers))
        assert set(peers) <= set(CELLULAR.values())


def show(title, command):
    print(title); print(subprocess.run(command, shell=True, capture_output=True, text=True).stdout[:6000], flush=True)


def forgotten(bench, app, number):
    """The scenario of recovery(), with a look at whatever is left."""
    apps = Tablet(app)

    def back():
        started = time.monotonic()
        while True:
            try:
                expect(apps.get("/", timeout=3), b"hello 10.64.0.2")
                break
            except OSError:
                assert time.monotonic() - started < 40
                time.sleep(0.2)
        app.wait(10, state="up")

    waiting = [apps.connect((WEB, HOLD)) for _ in range(300)]
    for sock in waiting[::2]:
        sock.shutdown(socket.SHUT_WR)
    time.sleep(float(os.environ.get("PAUSE", "0.5")))
    before = subprocess.run("ip netns exec ios ss -Htn state connected sport = :7890 | wc -l; ip netns exec tab ss -Htn state connected dport = :7890 | awk '$2 + $3 > 0' | wc -l", shell=True, capture_output=True, text=True).stdout.split()
    sh("ip -n ios addr flush dev en0")
    gone = time.monotonic()
    sh("ip netns exec ios ss --kill --tcp state connected sport = :7890")
    killed = time.monotonic()
    alive = subprocess.run("ip netns exec ios ss -Htnoei state connected sport = :7890", shell=True, capture_output=True, text=True).stdout
    with contextlib.suppress(OSError):
        apps.get("/", timeout=6)
    app.wait(10, state="searching")
    rule = "ip netns exec ios iptables %s OUTPUT -p tcp --tcp-flags RST RST -j DROP"
    sh(rule % "-I")
    sh("ip -n ios addr add 192.168.49.50/24 dev en0"); sh("ip -n ios route add default via 192.168.49.1 dev en0")
    back()
    sh(rule % "-D")
    started = time.monotonic()
    left = []
    for index, sock in enumerate(waiting):
        sock.settimeout(max(0.01, started + 4.5 - time.monotonic()))
        try:
            left.append((index, "got %r" % sock.recv(1)))
        except ConnectionResetError:
            sock.close()
        except TimeoutError:
            left.append((index, "nothing"))
    took = time.monotonic() - started
    if left:
        print("round %d: LEFT %s; connections before the kill: %s; away %.1f s" % (number, left[:12], before, started - gone))
        print("still alive on the phone right after the kill:", alive[:1500] or "none", "; the kill took %.2f s" % (killed - gone))
        print("the engine:", open(bench.path("engine-0.log")).read()[-1500:])
        show("tablet:", "ip netns exec tab ss -tnoei dport = :7890")
        show("phone:", "ip netns exec ios ss -tnoei sport = :7890")
        began = time.monotonic()
        for index, what in left:
            waiting[index].settimeout(30)
            try:
                print("  later: %d %r after %.1f s" % (index, waiting[index].recv(1), time.monotonic() - started))
            except OSError as error:
                print("  later: %d %s after %.1f s" % (index, type(error).__name__, time.monotonic() - started))
            waiting[index].close()
    else:
        print("round %d: all known after %.1f s; before %s%s" % (number, took, before, "; ALIVE AFTER THE KILL " + alive[:300] if alive.strip() else ""), flush=True)
    time.sleep(0.5)
    return bool(left)


def run(bench):
    bench.start("net", "inet.log", sys.executable, os.path.join(HERE, "inet.py"))
    bench.wait_for_log("inet.log", "ready")
    app = bench.app(0)
    discovery(bench, app)
    if os.environ.get("FULL"):  # everything that comes before this scenario in the real bench
        transfers(app); dns(app); udp(app); tcp(app)
        in_parallel((wrong_code, bench), (broken_cellular, bench), (frozen_app, bench), (slow_link, bench), (ipv6_only, bench))
    end = time.monotonic() + float(os.environ.get("SECONDS_TO_RUN", "250"))
    number = bad = 0
    while time.monotonic() < end:
        number += 1
        bad += forgotten(bench, app, number)
    print("ROUNDS %d, WITH SOMETHING LEFT %d" % (number, bad), flush=True)
    results["FAIL"] += bad


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--engine", required=True)
    parser.add_argument("--sing-box")
    parser.add_argument("--work", required=True, help="folder for logs")
    bench = Bench(parser.parse_args())
    started = time.monotonic()
    try:
        run(bench)
    finally:
        bench.close()
    print("%(PASS)d passed, %(FAIL)d failed, %(SKIP)d skipped" % results, "in %d s" % (time.monotonic() - started))
    sys.exit(1 if results["FAIL"] else 0)


if __name__ == "__main__":
    main()
