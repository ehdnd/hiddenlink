"""Plays the Android app towards the engine: control socket, tun device and process, as in section 2.1 of the contract.

Must run in the namespace tab, because abstract unix sockets belong to a network namespace.
"""

import contextlib
import fcntl
import json
import os
import secrets
import socket
import struct
import subprocess
import threading
import time

ENGINE_UID = int(os.environ.get("ENGINE_UID", 10123))  # an ordinary user, like an app; see the routing in topo.sh
TUNSETIFF, IFF_TUN, IFF_NO_PI = 0x400454CA, 0x0001, 0x1000
MTU = 8500
GONE = {"state": "gone"}  # the engine has closed the control connection, which it never does by itself


def start_as_app(program, *arguments, **options):
    """Run a program in this namespace as the engine's user. It is started as /proc/self/fd/N, because that user
    may not be allowed into the folder of the program."""
    with open(program, "rb") as file:
        return subprocess.Popen(
            [os.path.basename(program), *arguments],
            executable="/proc/self/fd/%d" % file.fileno(),
            pass_fds=[file.fileno()],
            user=ENGINE_UID,
            group=ENGINE_UID,
            extra_groups=[],
            cwd="/",
            **options,
        )


class FakeApp:
    """One engine. Several can run side by side: number 0 carries the traffic of all apps once it has a tun,
    the others only that of sockets which are bound to their tun."""

    def __init__(self, engine, log, number=0):
        self.tun = "tun%d" % number
        self.address = "172.19.%d.1" % number
        self.dns = "172.19.%d.2" % number
        self.history = []  # (time, state message)
        self.stats = {}
        self.changed = threading.Condition()

        name = "hl-" + secrets.token_hex(8)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            listener.bind("\0" + name)
            listener.listen(1)
            listener.settimeout(5)
            with open(log + ".err", "ab") as output:
                self.process = start_as_app(
                    engine, "-sock", name, stdin=subprocess.DEVNULL, stdout=output, stderr=output
                )
            try:
                self.control, _ = listener.accept()
            except TimeoutError:
                self.process.kill()
                raise AssertionError("the engine does not connect to the control socket") from None
        _, uid, _ = struct.unpack("3i", self.control.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
        assert uid == ENGINE_UID, "somebody else is on the control socket"
        self.reader = threading.Thread(target=self._read, args=(log,), daemon=True)
        self.reader.start()

    # -- from the engine

    def _read(self, log):
        started = time.monotonic()
        with contextlib.suppress(OSError), self.control.makefile("rb") as lines, open(log, "a") as copy:
            for line in lines:
                now, message = time.monotonic(), json.loads(line)
                print("%7.2f %s" % (now - started, line.decode().strip()), file=copy, flush=True)
                with self.changed:
                    if message["t"] == "state":
                        self.history.append((now, message))
                    elif message["t"] == "stats":
                        self.stats = message
                    self.changed.notify_all()
        with self.changed:
            self.history.append((time.monotonic(), GONE))
            self.changed.notify_all()

    @property
    def state(self):
        return self.history[-1][1] if self.history else {"state": "none"}

    @property
    def gone(self):
        return self.state is GONE

    def wait(self, timeout, **wanted):
        """Seconds until the engine's state message has these values, for example wait(10, state="up")."""
        started = time.monotonic()
        with self.changed:
            self.changed.wait_for(lambda: self.gone or wanted.items() <= self.state.items(), timeout)
            seconds = time.monotonic() - started
            assert wanted.items() <= self.state.items(), "after %.1f s the engine says %s" % (seconds, self.state)
        return seconds

    # -- to the engine

    def send(self, message, *fds):
        socket.send_fds(self.control, [json.dumps(message).encode() + b"\n"], fds)

    def config(self, port, code, address=""):
        self.send(
            {
                "t": "config",
                "port": port,
                "user": "tab",
                "pass": code,
                "dns": ["1.1.1.1", "8.8.8.8"],
                "dns_ip": self.dns,
                "addr": address,
            }
        )

    def nets(self, *addresses):
        """The addresses of the tablet's own access point, none when it is off."""
        nets = [{"name": "ap0", "addr": address, "prefix": 24} for address in addresses]
        self.send({"t": "nets", "nets": nets})

    def establish(self):
        """What VpnService.Builder.establish() does, then the descriptor goes to the engine."""
        fd = os.open("/dev/net/tun", os.O_RDWR | os.O_NONBLOCK)
        fcntl.ioctl(fd, TUNSETIFF, struct.pack("16sH22x", self.tun.encode(), IFF_TUN | IFF_NO_PI))
        for command in (
            "link set %s mtu %d up" % (self.tun, MTU),
            "addr add %s/30 dev %s" % (self.address, self.tun),
            "route add default dev %s table 100 metric 1%s" % (self.tun, self.tun[3:]),
        ):
            subprocess.run(["ip", *command.split()], check=True)
        self.send({"t": "tun", "mtu": MTU}, fd)
        os.close(fd)

    def stop(self):
        """Ask the engine to quit and return its exit code."""
        with contextlib.suppress(OSError):
            self.send({"t": "quit"})
        try:
            return self.process.wait(5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            return self.process.wait()
        finally:
            self.control.close()
