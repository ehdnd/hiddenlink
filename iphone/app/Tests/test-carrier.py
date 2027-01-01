#!/usr/bin/env python3
"""Runs build/hiddenlink-cli on a Mac behind a carrier without IPv4, which is the program engine/internal/fakecarrier.
Uses sudo.

The tablet asks for IPv4 addresses only. On such a carrier the system has to ask how these look in IPv6. If it misses
the answer, it does not ask again for up to a minute, and the server has to get through all the same.
"""
import argparse
import contextlib
import importlib.util
import pathlib
import re
import struct
import subprocess
import sys
import threading
import time
import traceback

PORT = 7898
CODE = "123456"
HERE = pathlib.Path(__file__).resolve().parent
SERVER = HERE.parent / "build" / "hiddenlink-cli"

# Everybody on this internet echoes, apart from the last one, who refuses connections.
SOMEBODY = "198.51.100.7"
NOBODY = "203.0.113.1"
# What the two prefixes of the carrier make of them. The first one is the one that it tells.
OWN = "2001:db8:6464::c633:6407"
WELL_KNOWN = "64:ff9b::c633:6407"

AT_ONCE = 0.8
AFTER_A_MOMENT = 2.5

spec = importlib.util.spec_from_file_location("client", HERE / "test-server.py")
client = importlib.util.module_from_spec(spec)
spec.loader.exec_module(client)
client.options = argparse.Namespace(server=("127.0.0.1", PORT), code=CODE)


def wait_until(condition, problem, seconds=20):
    end = time.monotonic() + seconds
    while not condition():
        assert time.monotonic() < end, problem()
        time.sleep(0.05)


def collect(stream):
    """A list to which the lines of the stream are added as they come."""
    lines = []
    threading.Thread(target=lambda: lines.extend(iter(stream.readline, "")), daemon=True).start()
    return lines


class Carrier:
    def __init__(self, process):
        self.process = process
        self.log = collect(process.stderr)
        self.interface = process.stdout.readline().strip()
        assert self.interface, f"no interface: {self.log}"

    def order(self, text):
        self.process.stdin.write(text + "\n")
        self.process.stdin.flush()

    def seen(self, port=7):
        """The addresses by which the phone asked for SOMEBODY, in order."""
        found = (re.search(r"(tcp|udp) \[(\S+)\]:(\d+)$", line.strip()) for line in self.log)
        return [match[2] for match in found if match and match[3] == str(port) and match[2].endswith(":c633:6407")]


@contextlib.contextmanager
def carrier(program, *orders):
    """The system takes the interface for a network that it uses only when asked to, as a phone on Wi-Fi does."""
    command = ["sudo", program]
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as process:
        service = "State:/Network/Service/fakecarrier"
        try:
            it = Carrier(process)
            for order in orders:
                it.order(order)
            subprocess.run(["sudo", "ifconfig", it.interface, "inet6", "2001:db8:64::2", "prefixlen", "64", "up"], check=True)
            subprocess.run(["sudo", "scutil"], check=True, text=True, input=f"""
                d.init
                d.add InterfaceName {it.interface}
                d.add Addresses * 2001:db8:64::2
                d.add PrefixLength * 64
                d.add DestAddresses * ::
                d.add Flags * 0
                d.add Router 2001:db8:64::1
                set {service}/IPv6
                d.init
                d.add ServerAddresses * 2001:db8:64::1
                set {service}/DNS
                d.init
                d.add PrimaryRank Last
                set {service}
                """)
            yield it
        except Exception:
            print("".join(it.log[-60:]))
            raise
        finally:
            subprocess.run(["sudo", "scutil"], text=True, input=f"remove {service}/IPv6\nremove {service}/DNS\nremove {service}\n")
            process.stdin.close()


@contextlib.contextmanager
def server(interface):
    command = [SERVER, "--port", str(PORT), "--code", CODE, "--egress", "cellular", "--cellular", interface]
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as process:
        try:
            log = collect(process.stdout)
            wait_until(lambda: any("cellular=detour" in line for line in log), lambda: f"no way out: {log}")
            yield
        finally:
            process.kill()


def check(interface):
    """What the app's own check says about the interface."""
    report = subprocess.run([SERVER, "--check", "--cellular", interface], stdout=subprocess.PIPE, text=True, check=True).stdout
    print(report)
    return dict(re.findall(rf"^\[{interface}\] DNS (\S+): (.*)$", report, re.M))


def time_to_reach_somebody():
    start = time.monotonic()
    with client.open_tunnel(SOMEBODY, 7) as connection:
        connection.sendall(b"hello")
        assert client.receive(connection, 5) == b"hello"
    return time.monotonic() - start


def expect_the_rest_to_work_at_once():
    for _ in range(3):
        took = time_to_reach_somebody()
        assert took < AT_ONCE, f"took {took:.2f} s"
    start = time.monotonic()
    client.expect_refusal(NOBODY, 7, 5)
    took = time.monotonic() - start
    assert took < AT_ONCE, f"the refusal took {took:.2f} s"
    with client.open_tunnel(client.MAGIC_NAME, 0) as connection:
        connection.settimeout(AT_ONCE)
        connection.sendall(b"\1" + client.address(SOMEBODY, 7) + struct.pack(">H", 5) + b"hello")
        assert client.receive(connection, 7) == struct.pack(">H", 5) + b"hello"


def test_a_carrier_that_tells(program):
    with carrier(program, "talking") as it, server(it.interface):
        took = time_to_reach_somebody()
        assert took < AT_ONCE, f"took {took:.2f} s"
        expect_the_rest_to_work_at_once()
        assert set(it.seen()) == {OWN}, it.seen()
        result = check(it.interface)["8.8.8.8"]
        assert result.startswith("됨") and "2001:db8:6464::808:808" in result, result

        # What it told is good for a few seconds only. After that the server uses what it has learned.
        it.order("silent")
        start = time.monotonic()
        while (took := time_to_reach_somebody()) < AT_ONCE:
            assert time.monotonic() - start < 60, "the system still knows"
            time.sleep(0.5)
        print(f"the system forgot after {time.monotonic() - start:.0f} s, and the connection took {took:.2f} s")
        assert took < AFTER_A_MOMENT, f"took {took:.2f} s"
        expect_the_rest_to_work_at_once()
        assert set(it.seen()) == {OWN}, it.seen()


def test_a_carrier_that_does_not_tell(program):
    with carrier(program, "silent") as it, server(it.interface):
        took = time_to_reach_somebody()
        print(f"the first connection took {took:.2f} s")
        assert took < AFTER_A_MOMENT, f"took {took:.2f} s"
        expect_the_rest_to_work_at_once()
        assert set(it.seen()) == {WELL_KNOWN}, it.seen()
        results = check(it.interface)
        assert results["8.8.8.8"].startswith("안 됨") and results["64:ff9b::808:808"].startswith("됨"), results


def test_a_carrier_without_the_well_known_prefix(program):
    """The server has learned the prefix while it looked for a way out, before the tablet came."""
    with carrier(program, "talking", "unusual") as it, server(it.interface):
        it.order("silent")
        wait_until(lambda: check(it.interface)["8.8.8.8"].startswith("안 됨"), lambda: "the system still knows", 60)
        took = time_to_reach_somebody()
        assert AT_ONCE < took < AFTER_A_MOMENT, f"took {took:.2f} s"
        expect_the_rest_to_work_at_once()
        assert set(it.seen()) == {OWN}, it.seen()


def main():
    failures = 0
    for test in (test_a_carrier_that_tells, test_a_carrier_that_does_not_tell, test_a_carrier_without_the_well_known_prefix):
        try:
            test(sys.argv[1])
            print(f"ok     {test.__name__}", flush=True)
        except Exception:
            failures += 1
            print(f"FAILED {test.__name__}\n{traceback.format_exc()}", flush=True)
    sys.exit(1 if failures else 0)


main()
