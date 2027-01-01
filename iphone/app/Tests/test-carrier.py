#!/usr/bin/env python3
"""Runs build/hiddenlink-cli on a Mac behind a carrier without IPv4, which is the program engine/internal/fakecarrier.
Uses sudo.

The tablet asks for IPv4 addresses only. On such a carrier the system has to ask how these look in IPv6. Without an
answer it asks again after 1, 2, 4, 8 and 16 seconds, and when it is told that there is no such thing, it believes that
for about a minute. The server has to get through all the same.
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
# What the two prefixes of the carrier make of somebody. The first one is the one that it tells.
OWN = "2001:db8:6464::c633:6407"
WELL_KNOWN = "64:ff9b::c633:6407"

AT_ONCE = 0.8
AFTER_A_MOMENT = 3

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

    def seen(self, end=":c633:6407", port=7):
        """The addresses by which the phone asked for somebody, or for another address with this end."""
        found = (re.search(r"(tcp|udp) \[(\S+)\]:(\d+)$", line.strip()) for line in self.log)
        return {match[2] for match in found if match and match[3] == str(port) and match[2].endswith(end)}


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
def server(interface, cellular):
    """The system offers the interface ("available"), as on a phone, or the server has to find it on its own ("detour")."""
    command = [SERVER, "--port", str(PORT), "--code", CODE, "--egress", "cellular", "--cellular", interface]
    if cellular == "available":
        command.append("--offered")
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as process:
        try:
            log = collect(process.stdout)
            wait_until(lambda: f"cellular={cellular}" in "".join(log), lambda: f"no way out: {log}")
            known = len(log)
            yield
            assert all(f"cellular={cellular}" in line for line in log[known:]), log
        finally:
            process.kill()


def check(interface):
    """What the app's own check says about the interface."""
    report = subprocess.run([SERVER, "--check", "--cellular", interface], stdout=subprocess.PIPE, text=True, check=True).stdout
    print(report)
    return dict(re.findall(rf"^\[{interface}\] DNS (.*?): (.*)$", report, re.M))


def time_to_connect():
    start = time.monotonic()
    with client.open_tunnel(SOMEBODY, 7) as connection:
        connection.sendall(b"hello")
        assert client.receive(connection, 5) == b"hello"
    return time.monotonic() - start


def time_to_get_a_datagram():
    """For an app that keeps sending, such as a call."""
    with client.open_tunnel(client.MAGIC_NAME, 0) as connection:
        connection.settimeout(0.1)
        connection.sendall(b"\1" + client.address(SOMEBODY, 7))
        start = time.monotonic()
        while time.monotonic() - start < 20:
            connection.sendall(struct.pack(">H", 5) + b"hello")
            with contextlib.suppress(TimeoutError):
                assert client.receive(connection, 7) == struct.pack(">H", 5) + b"hello"
                return time.monotonic() - start
    raise AssertionError("no answer to any datagram")


def expect_everything_to_work_at_once():
    for reach in time_to_connect, time_to_get_a_datagram, time_to_connect:
        took = reach()
        assert took < AT_ONCE, f"{reach.__name__}: {took:.2f} s"
    start = time.monotonic()
    client.expect_refusal(NOBODY, 7, 5)
    took = time.monotonic() - start
    assert took < AT_ONCE, f"the refusal took {took:.2f} s"


def test_a_carrier_that_tells(program, cellular, reach):
    with carrier(program, "talking") as it, server(it.interface, cellular):
        expect_everything_to_work_at_once()
        assert it.seen() == {OWN}, it.seen()
        result = check(it.interface)["8.8.8.8"]
        assert result.startswith("됨") and "통신사 대역" in result, result

        # What it told is good for a few seconds only. After that the server uses what it has learned.
        it.order("silent")
        start = time.monotonic()
        while (took := reach()) < AT_ONCE:
            assert time.monotonic() - start < 60, "the system still knows"
            time.sleep(0.5)
        print(f"the system forgot after {time.monotonic() - start:.0f} s, and {reach.__name__} was {took:.2f} s")
        assert took < AFTER_A_MOMENT, f"took {took:.2f} s"
        expect_everything_to_work_at_once()


def test_a_carrier_that_does_not_tell(program, cellular, reach):
    with carrier(program, "silent") as it, server(it.interface, cellular):
        took = reach()
        print(f"at first {reach.__name__} was {took:.2f} s")
        assert took < AFTER_A_MOMENT, f"took {took:.2f} s"
        expect_everything_to_work_at_once()
        assert it.seen() == {WELL_KNOWN}, it.seen()
        results = check(it.interface)
        assert results["8.8.8.8"].startswith("안 됨") and results["8.8.8.8(앱이 IPv6로 바꿈)"].startswith("됨"), results


def test_a_carrier_without_the_well_known_prefix(program, cellular, reach):
    """The server has learned the prefix while it looked for a way out, before the tablet came."""
    with carrier(program, "talking", "unusual") as it, server(it.interface, cellular):
        wait_until(lambda: it.seen(":808:808", 53), lambda: "the server did not look for a way out")
        time.sleep(0.5)
        it.order("silent")
        wait_until(lambda: check(it.interface)["8.8.8.8"].startswith("안 됨"), lambda: "the system still knows", 60)
        took = reach()
        assert AT_ONCE < took < AFTER_A_MOMENT, f"took {took:.2f} s"
        expect_everything_to_work_at_once()
        assert OWN in it.seen(), it.seen()


def main():
    failures = 0
    for test, *case in (
        (test_a_carrier_that_tells, "available", time_to_get_a_datagram),
        (test_a_carrier_that_tells, "detour", time_to_connect),
        (test_a_carrier_that_does_not_tell, "available", time_to_get_a_datagram),
        (test_a_carrier_that_does_not_tell, "available", time_to_connect),
        (test_a_carrier_that_does_not_tell, "detour", time_to_get_a_datagram),
        (test_a_carrier_without_the_well_known_prefix, "available", time_to_connect),
        (test_a_carrier_without_the_well_known_prefix, "detour", time_to_get_a_datagram),
    ):
        name = f"{test.__name__}, cellular={case[0]}, {case[1].__name__} first"
        try:
            test(sys.argv[1], *case)
            print(f"ok     {name}", flush=True)
        except Exception:
            failures += 1
            print(f"FAILED {name}\n{traceback.format_exc()}", flush=True)
    sys.exit(1 if failures else 0)


main()
