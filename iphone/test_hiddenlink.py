"""Tests for hiddenlink.py. Run in this directory: python3 -m unittest -v test_hiddenlink

They run on Linux and macOS without root and without internet. The parts that only exist on an iPhone
are tested on a second copy of the module that believes it runs there, with faked system calls.
"""

import asyncio
import contextlib
import errno
import importlib.util
import io
import ipaddress
import json
import os
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from types import SimpleNamespace
from unittest import mock

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "hiddenlink.py")


def load(platform=sys.platform, machine=None):
    """A fresh copy of the module, optionally as another platform would see it."""
    spec = importlib.util.spec_from_file_location("hiddenlink_" + platform, SCRIPT)
    module = importlib.util.module_from_spec(spec)
    uname = SimpleNamespace(machine=machine or os.uname().machine)
    with mock.patch("sys.platform", platform), mock.patch("os.uname", return_value=uname):
        spec.loader.exec_module(module)
    return module


hl = load()
hl.allow_many_files()
IP = ipaddress.ip_address
HELLO = b"\x05\x01\x02"
LOGIN = b"\x01\x03tab\x06123456"
LOGGED_IN = b"\x05\x02\x01\x00"
SUCCESS = b"\x05\x00\x00\x01" + bytes(6)


def request(host, port, command=1):
    """A SOCKS5 request for an IP address or, given as bytes, a domain name."""
    return bytes([5, command, 0]) + address(host, port, {4: 1, 6: 4, "name": 3})


def address(host, port, types):
    if isinstance(host, bytes):
        return bytes([types["name"], len(host)]) + host + struct.pack(">H", port)
    host = IP(host)
    return bytes([types[host.version]]) + host.packed + struct.pack(">H", port)


def frame(host, port, data):
    """A UoT frame."""
    return address(host, port, {4: 0, 6: 1, "name": 2}) + struct.pack(">H", len(data)) + data


class ServerCase(unittest.IsolatedAsyncioTestCase):
    """A server on 127.0.0.1 that is allowed to connect to 127.0.0.1."""

    allow_loopback = True

    async def asyncSetUp(self):
        if self.allow_loopback:
            allow = mock.patch.object(hl.Server, "_forbidden", return_value=False)
            allow.start()
            self.addCleanup(allow.stop)
        online = mock.patch.object(hl, "answers", mock.AsyncMock(return_value=True))  # no queries to the real internet
        online.start()
        self.addCleanup(online.stop)
        self.log = []
        self.server = hl.Server(0, "123456", hl.Egress("none"), "127.0.0.1", self.log.append)
        self.server.start()
        self.port = self.server.listener.getsockname()[1]

    async def asyncTearDown(self):
        tasks = [self.server.accepting, self.server.settling, *self.server.links]
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)

    async def client(self, data=b""):
        reader, writer = await asyncio.open_connection("127.0.0.1", self.port)
        self.addCleanup(writer.close)
        writer.write(data)
        return reader, writer

    async def connected(self, host, port):
        """A client whose CONNECT succeeded."""
        reader, writer = await self.client(HELLO + LOGIN + request(host, port))
        self.assertEqual(await within(reader.readexactly(14)), LOGGED_IN + SUCCESS)
        return reader, writer

    async def reply_to(self, data):
        """The reply code of a request."""
        reader, _ = await self.client(HELLO + LOGIN + data)
        self.assertEqual(await within(reader.readexactly(4)), LOGGED_IN)
        reply = await within(reader.read())
        self.assertEqual(reply[:1] + reply[2:], b"\x05\x00\x01" + bytes(6))
        return reply[1]

    async def listen(self, handler):
        """A TCP server on 127.0.0.1; returns its port."""
        server = await asyncio.start_server(handler, "127.0.0.1", 0, backlog=512)
        self.addCleanup(server.close)
        return server.sockets[0].getsockname()[1]


def within(awaitable, seconds=20):
    return asyncio.wait_for(awaitable, seconds)


async def echo(reader, writer):
    with contextlib.suppress(ConnectionError):
        while True:
            data = await reader.read(65536)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    writer.close()


class HandshakeTest(ServerCase):
    async def test_login_must_be_offered(self):
        reader, _ = await self.client(b"\x05\x01\x00")
        self.assertEqual(await within(reader.read()), b"\x05\xff")

    async def test_other_protocols_are_dropped(self):
        reader, _ = await self.client(b"GET / HTTP/1.1\r\n\r\n")
        self.assertEqual(await within(reader.read()), b"")

    async def test_wrong_login_is_refused_slowly(self):
        for login in (b"\x01\x03tab\x06000000", b"\x01\x03tab\x00", b"\x01\x05admin\x06123456"):
            with self.subTest(login=login):
                reader, _ = await self.client(HELLO + login)
                self.assertEqual(await within(reader.readexactly(4)), b"\x05\x02\x01\x01")
                started = time.monotonic()
                self.assertEqual(await within(reader.read()), b"")
                self.assertGreater(time.monotonic() - started, 0.7)

    async def try_code(self, code, source="127.0.0.1"):
        """What the server says to this code: 0 right, 1 wrong, None = it hangs up without a word."""
        reader, writer = await asyncio.open_connection("127.0.0.1", self.port, local_addr=(source, 0))
        writer.write(HELLO + b"\x01\x03tab" + bytes([len(code)]) + code)
        answer = await within(reader.read(4))
        while 2 <= len(answer) < 4:
            more = await within(reader.read(4 - len(answer)))
            if not more:
                break
            answer += more
        writer.close()
        self.assertEqual(answer[:3], b"\x05\x02\x01"[: len(answer)])
        return answer[3] if len(answer) == 4 else None

    async def test_codes_cannot_be_guessed(self):
        wrong = [b"%06d" % number for number in range(30)]
        answers = await asyncio.gather(*[self.try_code(code) for code in wrong])
        self.assertEqual(sorted(map(str, answers)), ["1"] * hl.WRONG_CODES + ["None"] * (30 - hl.WRONG_CODES))
        for code in b"123456", wrong[answers.index(1)]:  # neither the right one is answered now nor a wrong one
            self.assertIsNone(await self.try_code(code))
        with mock.patch.object(hl.time, "monotonic", return_value=time.monotonic() + hl.WRONG_CODE_MEMORY + 1):
            judged = self.server._judge("127.0.0.1", b"123456")
        self.assertTrue(judged)

    async def test_an_outdated_code_counts_once(self):
        for _ in range(3 * hl.WRONG_CODES):
            self.assertIs(self.server._judge("192.168.1.1", b"000000"), False)
        self.assertEqual(await self.try_code(b"123456"), 0)

    @unittest.skipIf(sys.platform == "darwin", "127.0.0.2 does not exist on macOS")
    async def test_a_known_device_is_not_locked_out(self):
        self.assertEqual(await self.try_code(b"123456", "127.0.0.2"), 0)
        for number in range(3 * hl.WRONG_CODES):
            self.server._judge("127.0.0.1", b"%06d" % number)
        self.assertIsNone(await self.try_code(b"123456"))
        self.assertEqual(await self.try_code(b"123456", "127.0.0.2"), 0)
        self.assertEqual(await self.try_code(b"999999", "127.0.0.2"), 1)  # one guess, then it is a stranger again
        self.assertIsNone(await self.try_code(b"999998", "127.0.0.2"))

    async def test_everything_in_one_segment(self):
        port = await self.listen(echo)
        reader, _ = await self.client(HELLO + LOGIN + request("127.0.0.1", port) + b"early data")
        expected = LOGGED_IN + SUCCESS + b"early data"
        self.assertEqual(await within(reader.readexactly(len(expected))), expected)

    async def test_byte_by_byte(self):
        port = await self.listen(echo)
        reader, writer = await self.client()
        for byte in HELLO + LOGIN + request("127.0.0.1", port) + b"x":
            writer.write(bytes([byte]))
            await asyncio.sleep(0.002)
        self.assertEqual(await within(reader.readexactly(15)), LOGGED_IN + SUCCESS + b"x")

    async def test_silent_client_is_dropped(self):
        with mock.patch.object(hl, "HANDSHAKE_TIMEOUT", 0.2):
            reader, _ = await self.client(HELLO)
            self.assertEqual(await within(reader.readexactly(2)), b"\x05\x02")
            with self.assertRaises(ConnectionResetError):
                await within(reader.read())

    async def test_unsupported_requests(self):
        for command in (2, 3, 9):
            self.assertEqual(await self.reply_to(request("1.2.3.4", 80, command)), 7)
        self.assertEqual(await self.reply_to(b"\x05\x01\x00\x05\x00\x00"), 8)


class ConnectTest(ServerCase):
    async def test_refused(self):
        # macOS says nothing at all for a port that is bound without listening, so this one is really closed.
        with socket.create_server(("127.0.0.1", 0)) as listener:
            port = listener.getsockname()[1]
        self.assertEqual(await self.reply_to(request("127.0.0.1", port)), 5)

    async def test_errors_become_reply_codes(self):
        cases = {errno.ENETUNREACH: 3, errno.ENETDOWN: 3, errno.EADDRNOTAVAIL: 3, errno.EHOSTUNREACH: 4,
                 errno.ECONNREFUSED: 5, errno.ETIMEDOUT: 6, errno.EMFILE: 1, None: 1}  # fmt: skip
        for number, code in cases.items():
            failure = OSError(number, "failed") if number else OSError("failed")
            with self.subTest(number=number), mock.patch.object(self.server.egress, "connect", side_effect=failure):
                self.assertEqual(await self.reply_to(request("1.2.3.4", 80)), code)

    async def test_no_answer(self):
        async def never(*_):
            await asyncio.sleep(60)

        with mock.patch.object(self.server.egress, "connect", never), mock.patch.object(hl, "CONNECT_TIMEOUT", 0.1):
            self.assertEqual(await self.reply_to(request("1.2.3.4", 80)), 6)

    async def test_repeated_timeouts_question_the_interface(self):
        async def never(*_):
            await asyncio.sleep(60)

        settled = []

        async def settle():
            settled.append(True)

        self.server.egress.connect, self.server.egress.settle = never, settle
        with mock.patch.object(hl, "CONNECT_TIMEOUT", 0.02):
            for expected in ([], [], [True]):
                await self.reply_to(request("1.2.3.4", 80))
                self.assertEqual(settled, expected)

    async def test_success_proves_the_way_out(self):
        self.server.egress.silent = True
        await self.connected("127.0.0.1", await self.listen(echo))
        self.assertFalse(self.server.egress.silent)

    async def test_silent_egress_is_asked_again(self):
        await self.server.settling
        self.server.egress.settle, self.server.egress.silent = mock.AsyncMock(), False
        self.server.refresh()
        await self.server.settling
        self.server.egress.settle.assert_not_called()
        self.server.egress.silent = True
        self.server.refresh()
        self.server.refresh()
        await self.server.settling
        self.server.egress.settle.assert_called_once()

    async def test_domain_with_several_addresses(self):
        port = await self.listen(echo)
        attempts = []
        connect = self.server.egress.connect

        async def flaky(kind, address, port):
            attempts.append(address)
            if len(attempts) < 3:
                raise ConnectionRefusedError(errno.ECONNREFUSED, "refused")
            return await connect(kind, address, port)

        lookup = mock.AsyncMock(return_value=[IP("127.0.0.1")] * 3)
        with mock.patch.object(self.server.egress, "connect", flaky):
            with mock.patch.object(self.server.resolver, "lookup", lookup):
                await self.connected(b"three.test", port)
        self.assertEqual(len(attempts), 3)

    async def test_address_written_as_domain(self):
        port = await self.listen(echo)
        await self.connected(b"127.0.0.1", port)


class ForbiddenTest(ServerCase):
    allow_loopback = False

    async def test_destinations(self):
        self.server.wifi = ipaddress.ip_interface("192.168.49.50/24")
        four = "127.0.0.1", "0.0.0.0", "169.254.1.1", "224.0.0.251", "192.168.49.1", "192.168.49.50"
        six = "::1", "::", "fe80::1", "ff02::1", "::ffff:127.0.0.1", "::ffff:192.168.49.7"
        for host in (*four, *six, b"127.0.0.1"):
            with self.subTest(host=host):
                with self.assertRaises(hl.Rejected) as caught:
                    await self.server.resolve(host if isinstance(host, bytes) else IP(host))
                self.assertEqual(caught.exception.code, 2)

    async def test_name_of_a_forbidden_address(self):
        found = mock.AsyncMock(return_value=[IP("127.0.0.1"), IP("9.9.9.9")])
        with mock.patch.object(self.server.resolver, "lookup", found):
            self.assertEqual(await self.server.resolve(b"rebind.test"), [IP("9.9.9.9")])

    async def test_reply(self):
        self.assertEqual(await self.reply_to(request("127.0.0.1", self.port)), 2)


class PeerTest(ServerCase):
    async def test_strangers_get_nothing(self):
        self.server.wifi_name = "nosuch0"
        for wifi in (None, ipaddress.ip_interface("192.168.49.50/24")):
            with mock.patch.object(hl, "interface_address", return_value=wifi):
                self.server.refresh()
                reader, _ = await self.client(HELLO)
                with contextlib.suppress(ConnectionResetError):  # macOS resets, because the greeting is left unread
                    self.assertEqual(await within(reader.read()), b"")

    async def test_who_may_connect(self):
        allowed = self.server._from_wifi
        self.server.wifi, self.server.wifi_known = ipaddress.ip_interface("192.168.49.50/24"), True
        self.assertTrue(allowed("192.168.49.50", "192.168.49.1"))
        self.assertFalse(allowed("192.168.49.50", "192.168.50.1"))  # routed in from elsewhere
        self.assertFalse(allowed("10.64.0.2", "192.168.49.1"))  # arrived over cellular
        self.server.wifi = None
        self.assertFalse(allowed("192.168.49.50", "192.168.49.1"))
        self.server.wifi_known = False
        self.server.egress.interface, self.server.egress.v4 = "pdp_ip0", "10.64.0.2"
        self.assertTrue(allowed("192.168.49.50", "192.168.49.1"))
        self.assertFalse(allowed("192.168.49.50", "8.8.8.8"))
        self.assertFalse(allowed("10.64.0.2", "10.64.0.1"))

    async def test_new_wifi_address_is_noticed_at_once(self):
        self.server.wifi = ipaddress.ip_interface("192.168.49.50/24")
        reader, _ = await self.client(HELLO)
        self.assertEqual(await within(reader.readexactly(2)), b"\x05\x02")

    async def test_connections_of_a_lost_address_are_reset(self):
        reader, _ = await self.connected("127.0.0.1", await self.listen(echo))
        self.server.refresh()
        self.assertEqual(len(self.server.links), 1)
        with mock.patch.object(hl, "is_own_address", return_value=False):
            self.server.refresh()
        with self.assertRaises(ConnectionResetError):
            await within(reader.read())

    async def test_own_addresses(self):
        self.assertTrue(hl.is_own_address("127.0.0.1"))
        self.assertFalse(hl.is_own_address("203.0.113.77"))


class ListenerTest(ServerCase):
    async def test_restart(self):
        self.server.restart()
        await asyncio.sleep(0.05)
        self.port = self.server.listener.getsockname()[1]
        reader, _ = await self.client(HELLO)
        self.assertEqual(await within(reader.readexactly(2)), b"\x05\x02")

    @unittest.skipUnless(sys.platform == "linux", "only Linux lets a listener be broken like this")
    async def test_dead_listener_is_replaced(self):
        self.server.port = self.port
        self.server.listener.shutdown(socket.SHUT_RDWR)
        await asyncio.sleep(0.3)
        reader, _ = await self.client(HELLO)
        self.assertEqual(await within(reader.readexactly(2)), b"\x05\x02")

    async def test_out_of_descriptors(self):
        """Waiting clients are served later instead of being turned away."""
        with mock.patch.object(socket.socket, "accept", side_effect=OSError(errno.EMFILE, "too many open files")):
            reader, _ = await self.client(HELLO)
            await asyncio.sleep(0.05)
        self.assertEqual(await within(reader.readexactly(2)), b"\x05\x02")

    async def test_port_in_use(self):
        with self.assertRaises(OSError):
            hl.Server(self.port, "123456", hl.Egress("none"), "127.0.0.1").start()


class RelayTest(ServerCase):
    async def test_client_finishes_first(self):
        async def count(reader, writer):
            data = await reader.read()
            await asyncio.sleep(0.1)
            writer.write(b"got %d" % len(data))
            writer.close()

        reader, writer = await self.connected("127.0.0.1", await self.listen(count))
        writer.write(b"x" * 300000)
        writer.write_eof()
        self.assertEqual(await within(reader.read()), b"got 300000")

    async def test_server_finishes_first(self):
        received = asyncio.get_running_loop().create_future()

        async def greet(reader, writer):
            writer.write(b"bye")
            writer.write_eof()
            received.set_result(await reader.read())
            writer.close()

        reader, writer = await self.connected("127.0.0.1", await self.listen(greet))
        self.assertEqual(await within(reader.read()), b"bye")
        writer.write(b"still here")
        writer.write_eof()
        self.assertEqual(await within(received), b"still here")

    async def test_reset_is_passed_on(self):
        async def break_off(reader, writer):
            writer.write(b"part")
            await writer.drain()
            await reader.readexactly(1)
            writer.get_extra_info("socket").setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            writer.close()

        reader, writer = await self.connected("127.0.0.1", await self.listen(break_off))
        self.assertEqual(await within(reader.readexactly(4)), b"part")
        writer.write(b"x")
        with self.assertRaises(ConnectionResetError):
            await within(reader.read())

    async def test_half_closed_connection_does_not_stay_forever(self):
        async def ignore(reader, writer):
            await asyncio.sleep(60)

        port = await self.listen(ignore)
        with mock.patch.object(hl, "HALF_CLOSED_IDLE", 0.2):
            reader, writer = await self.connected("127.0.0.1", port)
            writer.write_eof()
            with self.assertRaises(ConnectionResetError):
                await within(reader.read())

    async def test_an_upload_does_not_hide_in_buffers(self):
        target = socket.create_server(("127.0.0.1", 0))  # accepts nothing, so nobody reads
        self.addCleanup(target.close)
        target.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 65536)
        reader, writer = await self.connected("127.0.0.1", target.getsockname()[1])
        sock = writer.get_extra_info("socket")
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 65536)
        writer.transport.set_write_buffer_limits(0)
        accepted = 0
        with contextlib.suppress(asyncio.TimeoutError):
            while accepted < 50_000_000:
                writer.write(bytes(65536))
                await within(writer.drain(), 1)
                accepted += 65536
        self.assertLess(accepted, 3_000_000)
        writer.transport.abort()

    async def test_slow_reader_stops_the_sender(self):
        async def flood(reader, writer):
            with contextlib.suppress(ConnectionError):
                while True:
                    writer.write(bytes(65536))
                    await writer.drain()

        await self.connected("127.0.0.1", await self.listen(flood))
        before = -1
        while self.server.received != before:
            before = self.server.received
            await asyncio.sleep(0.3)
        self.assertLess(before, 40e6)  # only kernel buffers fill up

    async def test_300_connections(self):
        asyncio.get_running_loop().set_debug(False)  # unittest turns it on, far too slow for this
        port = await self.listen(echo)

        async def one(number):
            reader, writer = await self.connected("127.0.0.1", port)
            text = b"%d " % number * 1000
            writer.write(text)
            writer.write_eof()
            return await reader.read() == text

        self.assertTrue(all(await within(asyncio.gather(*map(one, range(300))))))
        await asyncio.sleep(0.1)
        self.assertEqual(len(self.server.links), 0)

    async def test_a_fast_transfer_leaves_room_for_others(self):
        async def flood(reader, writer):
            with contextlib.suppress(ConnectionError):
                while True:
                    writer.write(bytes(1 << 20))
                    await writer.drain()

        reader, _ = await self.connected("127.0.0.1", await self.listen(flood))

        async def drain():
            while await reader.read(1 << 20):
                pass

        draining = asyncio.ensure_future(drain())
        started = time.monotonic()
        await self.connected("127.0.0.1", await self.listen(echo))
        self.assertLess(time.monotonic() - started, 1)
        draining.cancel()


class UdpTest(ServerCase):
    def udp_echo(self):
        """An echo server that also reports the source port it saw; returns its port."""
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.bind(("127.0.0.1", 0))
        sock.setblocking(False)

        def answer():
            data, source = sock.recvfrom(65535)
            sock.sendto(b"%d|" % source[1] + data, source)

        loop = asyncio.get_running_loop()
        loop.add_reader(sock, answer)
        self.addCleanup(sock.close)
        self.addCleanup(loop.remove_reader, sock)
        return sock.getsockname()[1]

    async def tunnel(self, header):
        reader, writer = await self.client(HELLO + LOGIN + request(b"SP.v2.udp-over-tcp.arpa", 0) + header)
        self.assertEqual(await within(reader.readexactly(14)), LOGGED_IN + SUCCESS)
        return reader, writer

    async def read_frame(self, reader):
        kind = (await within(reader.readexactly(1)))[0]
        self.assertEqual(kind, 0)
        host, port, size = struct.unpack(">4sHH", await within(reader.readexactly(8)))
        return str(IP(host)), port, await within(reader.readexactly(size))

    ANY = b"\x00" + b"\x01" + bytes(6)  # not connected, 0.0.0.0:0

    async def test_one_socket_many_destinations(self):
        first, second = self.udp_echo(), self.udp_echo()
        reader, writer = await self.tunnel(self.ANY)
        seen = set()
        for port in (first, second, first):
            writer.write(frame("127.0.0.1", port, b"x" * 1200))
            host, source, data = await self.read_frame(reader)
            self.assertEqual((host, source), ("127.0.0.1", port))
            mapped, _, payload = data.partition(b"|")
            self.assertEqual(payload, b"x" * 1200)
            seen.add(mapped)
        self.assertEqual(len(seen), 1)

    async def test_connected_stream(self):
        port = self.udp_echo()
        reader, writer = await self.tunnel(b"\x01" + address("127.0.0.1", port, {4: 1}))
        writer.write(struct.pack(">H", 5) + b"hello")
        size = struct.unpack(">H", await within(reader.readexactly(2)))[0]
        self.assertTrue((await within(reader.readexactly(size))).endswith(b"|hello"))

    async def test_domain_destination(self):
        port = self.udp_echo()
        reader, writer = await self.tunnel(self.ANY)
        with mock.patch.object(self.server.resolver, "lookup", mock.AsyncMock(return_value=[IP("127.0.0.1")])):
            writer.write(frame(b"echo.test", port, b"hi"))
            self.assertEqual((await self.read_frame(reader))[:2], ("127.0.0.1", port))

    async def test_undeliverable_datagrams_are_dropped(self):
        port = self.udp_echo()
        reader, writer = await self.tunnel(self.ANY)
        with mock.patch.object(self.server.resolver, "lookup", side_effect=hl.Rejected(4)):
            writer.write(frame(b"nothere.test", 53, b"lost"))
            writer.write(frame("127.0.0.1", port, bytes(65535)))
            writer.write(frame("127.0.0.1", 0, b"no port"))
            writer.write(frame("127.0.0.1", port, b""))
            self.assertTrue((await self.read_frame(reader))[2].endswith(b"|"))

    async def test_idle_stream_is_closed(self):
        with mock.patch.object(hl, "UDP_IDLE", 0.3):
            port = self.udp_echo()
            reader, writer = await self.tunnel(self.ANY)
            started = time.monotonic()
            await asyncio.sleep(0.2)
            writer.write(frame("127.0.0.1", port, b"x"))
            await self.read_frame(reader)
            self.assertEqual(await within(reader.read()), b"")
            self.assertGreater(time.monotonic() - started, 0.45)

    async def test_stream_without_a_header_is_closed(self):
        with mock.patch.object(hl, "UDP_IDLE", 0.1):
            reader, _ = await self.tunnel(b"")
            with self.assertRaises(ConnectionResetError):
                await within(reader.read())

    async def test_garbage_ends_the_stream(self):
        reader, writer = await self.tunnel(self.ANY)
        writer.write(b"\x07garbage")
        self.assertEqual(await within(reader.read()), b"")

    async def test_burst(self):
        port = self.udp_echo()
        reader, writer = await self.tunnel(self.ANY)
        numbers = [struct.pack(">I", number) for number in range(60)]
        writer.write(b"".join(frame("127.0.0.1", port, number * 300) for number in numbers))
        self.assertEqual([(await self.read_frame(reader))[2][-4:] for _ in numbers], numbers)


class DnsTest(unittest.IsolatedAsyncioTestCase):
    A, CNAME, AAAA = 1, 5, 28

    def answer(self, query, records=(), flags=0x8180):
        body = b"".join(
            name + struct.pack(">HHIH", kind, 1, ttl, len(data)) + data for name, kind, ttl, data in records
        )
        return query[:2] + struct.pack(">HHHHH", flags, 1, len(records), 0, 0) + query[12:] + body

    def test_reply_with_alias(self):
        query = hl.dns_query(b"www.example.test", self.A)
        records = [
            (b"\xc0\x0c", self.CNAME, 300, b"\x03cdn\xc0\x10"),
            (b"\x03cdn\xc0\x10", self.A, 60, bytes([203, 0, 113, 10])),
            (b"\x03cdn\x07example\x04test\x00", self.A, 90, bytes([203, 0, 113, 11])),
        ]
        found = hl.dns_addresses(query, self.answer(query, records))
        self.assertEqual(found, ([IP("203.0.113.10"), IP("203.0.113.11")], 60))

    def test_other_replies(self):
        query = hl.dns_query(b"example.test", self.A)
        self.assertEqual(hl.dns_addresses(query, self.answer(query, flags=0x8183)), ([], 600))  # no such name
        self.assertIsNone(hl.dns_addresses(query, self.answer(query, flags=0x8380)))  # truncated
        good = self.answer(query, [(b"\xc0\x0c", self.A, 60, bytes(4))])
        other = self.answer(hl.dns_query(b"example.com", self.A))
        bad = [
            self.answer(query, flags=0x8182),
            query,
            b"\0\0" + good[2:],
            query[:2] + other[2:],
            good[:-1],
            b"",
            good[:14],
        ]
        for reply in bad:
            with self.subTest(reply=reply), self.assertRaises(ValueError):
                hl.dns_addresses(query, reply)

    def test_bad_names(self):
        for name in (b"", b"a..b", b"x" * 64 + b".test"):
            with self.assertRaises(ValueError):
                hl.dns_query(name, self.A)

    async def resolver(self, *servers):
        """A resolver whose servers are functions: (kind, query) -> reply or None for silence."""
        egress = hl.Egress("none")
        self.asked = []

        async def connect(kind, address, port):
            self.assertEqual(port, 53)
            ours, theirs = socket.socketpair(socket.AF_UNIX, kind)
            for sock in (ours, theirs):
                sock.setblocking(False)
                self.addCleanup(sock.close)
            answer = servers[hl.DNS_SERVERS.index(address)]

            def respond():
                query = theirs.recv(4096)
                self.asked.append((str(address), kind))
                if kind == socket.SOCK_STREAM:
                    reply = answer(kind, query[2:])
                    reply = reply and struct.pack(">H", len(reply)) + reply
                else:
                    reply = answer(kind, query)
                asyncio.get_running_loop().remove_reader(theirs)
                if reply:
                    theirs.send(reply)

            asyncio.get_running_loop().add_reader(theirs, respond)
            return ours

        egress.connect = connect
        return hl.Resolver(egress)

    async def test_lookup_is_cached(self):
        resolver = await self.resolver(lambda _, q: self.answer(q, [(b"\xc0\x0c", self.A, 60, bytes([9, 9, 9, 9]))]))
        for name in (b"example.test", b"EXAMPLE.test."):
            self.assertEqual(await resolver.lookup(name), [IP("9.9.9.9")])
        self.assertEqual(self.asked, [("1.1.1.1", socket.SOCK_DGRAM)])

    async def test_truncated_reply_is_fetched_over_tcp(self):
        def answer(kind, query):
            if kind == socket.SOCK_DGRAM:
                return self.answer(query, flags=0x8380)
            return self.answer(query, [(b"\xc0\x0c", self.A, 60, bytes([9, 9, 9, 9]))])

        resolver = await self.resolver(answer)
        self.assertEqual(await resolver.lookup(b"big.test"), [IP("9.9.9.9")])
        self.assertEqual([kind for _, kind in self.asked], [socket.SOCK_DGRAM, socket.SOCK_STREAM])

    async def test_second_server(self):
        good = lambda _, query: self.answer(query, [(b"\xc0\x0c", self.A, 60, bytes([9, 9, 9, 9]))])  # noqa: E731
        for bad in (lambda *_: None, lambda _, query: self.answer(query, flags=0x8182)):
            with mock.patch.object(hl, "DNS_TIMEOUT", 0.1):
                resolver = await self.resolver(bad, good)
                self.assertEqual(await resolver.lookup(b"example.test"), [IP("9.9.9.9")])

    async def test_ipv6_only_name(self):
        def answer(_, query):
            wanted = struct.unpack(">H", query[-4:-2])[0]
            record = (b"\xc0\x0c", self.AAAA, 60, IP("2001:db8::1").packed)
            return self.answer(query, [record] if wanted == self.AAAA else [])

        resolver = await self.resolver(answer)
        self.assertEqual(await resolver.lookup(b"six.test"), [IP("2001:db8::1")])

    async def test_no_such_name_and_no_answer(self):
        missing = await self.resolver(lambda _, query: self.answer(query, flags=0x8183))
        silent = await self.resolver(lambda *_: None, lambda *_: None)
        with mock.patch.object(hl, "DNS_TIMEOUT", 0.05):
            for resolver in (missing, silent):
                with self.assertRaises(hl.Rejected) as caught:
                    await resolver.lookup(b"nothere.test")
                self.assertEqual(caught.exception.code, 4)


class Nat64Test(unittest.IsolatedAsyncioTestCase):
    def test_examples_of_rfc_6052(self):
        examples = {
            "2001:db8::/32": "2001:db8:c000:221::",
            "2001:db8:100::/40": "2001:db8:1c0:2:21::",
            "2001:db8:122::/48": "2001:db8:122:c000:2:2100::",
            "2001:db8:122:300::/56": "2001:db8:122:3c0:0:221::",
            "2001:db8:122:344::/64": "2001:db8:122:344:c0:2:2100::",
            "2001:db8:122:344::/96": "2001:db8:122:344::192.0.2.33",
        }
        for prefix, written in examples.items():
            with self.subTest(prefix=prefix):
                nat64 = hl.Nat64(ipaddress.ip_network(prefix))
                self.assertEqual(nat64.to_ipv6(IP("192.0.2.33")), IP(written))
                self.assertEqual(nat64.to_ipv4(IP(written)), IP("192.0.2.33"))
                self.assertEqual(hl.Nat64.learn(IP(written), IP("192.0.2.33")).network, ipaddress.ip_network(prefix))
        self.assertIsNone(hl.Nat64.learn(IP("2001:db8::1"), IP("192.0.2.33")))

    async def on_ipv6_only(self, lookup):
        """Where 9.9.9.9 is reached on a carrier without IPv4, given what the phone's resolver says."""
        with mock.patch.object(hl, "source_address", lambda _, to: "2001:db8::5" if to.version == 6 else None):
            egress = hl.Egress("none")
        with mock.patch.object(hl, "system_lookup", side_effect=lookup) as asked:
            reached = await asyncio.gather(*(egress.reachable(IP("9.9.9.9")) for _ in range(20)))
        self.assertEqual(len(set(reached)), 1)
        self.assertEqual(egress.original(reached[0]), IP("9.9.9.9"))
        self.assertEqual(egress.original(IP("2001:db8::7")), IP("2001:db8::7"))
        return str(reached[0]), asked.call_count

    async def test_prefix_from_the_literal(self):
        found = await self.on_ipv6_only(lambda host: [IP("2001:db8:64::909:909")] if host == "9.9.9.9" else [])
        self.assertEqual(found, ("2001:db8:64::909:909", 1))

    async def test_prefix_from_the_well_known_name(self):
        answers = {"9.9.9.9": [IP("::ffff:9.9.9.9")], "ipv4only.arpa": [IP("2001:db8:64::192.0.0.171")]}
        self.assertEqual(await self.on_ipv6_only(answers.get), ("2001:db8:64::909:909", 2))

    async def test_well_known_prefix(self):
        self.assertEqual(await self.on_ipv6_only(lambda host: []), ("64:ff9b::909:909", 2))

    async def test_not_needed_with_ipv4(self):
        for ours in ({4: "10.0.0.2", 6: "2001:db8::5"}, {4: "10.0.0.2", 6: None}, {4: None, 6: None}):
            with mock.patch.object(hl, "source_address", lambda _, to, ours=ours: ours[to.version]):
                self.assertEqual(await hl.Egress("none").reachable(IP("9.9.9.9")), IP("9.9.9.9"))

    async def test_system_lookup(self):
        items = [(socket.AF_INET, 1, 6, "", ("1.2.3.4", 0)), (socket.AF_INET6, 1, 6, "", ("fe80::1%en0", 0, 0, 4))]
        with mock.patch("socket.getaddrinfo", return_value=items):
            self.assertEqual(await hl.system_lookup("x"), [IP("fe80::1")])
        with mock.patch("socket.getaddrinfo", side_effect=socket.gaierror(8, "unknown")):
            self.assertEqual(await hl.system_lookup("x"), [])
        with mock.patch("threading.Thread.start", side_effect=RuntimeError("no more threads")):
            self.assertEqual(await hl.system_lookup("x"), [])


class FakeSocket:
    """Records what is set on it, for system calls that do not exist here."""

    def __init__(self, family=socket.AF_INET, kind=socket.SOCK_STREAM):
        self.family, self.type, self.options = family, kind, []

    def __enter__(self):
        return self

    def __exit__(self, *_):
        pass

    close = setblocking = lambda self, *_: None

    def setsockopt(self, *option):
        self.options.append(option)


class IphoneTest(unittest.IsolatedAsyncioTestCase):
    """The branches for iOS, on faked system calls."""

    def setUp(self):
        self.ios = load("darwin", "iPhone15,2")

    def test_platforms(self):
        with mock.patch.object(hl.socket, "socket", side_effect=OSError(errno.ENETUNREACH, "no")):
            self.assertEqual(self.ios.Egress("auto").candidates[:2], ["pdp_ip0", "pdp_ip1"])
            self.assertEqual(load("ios", "arm64").Egress("auto").candidates[0], "pdp_ip0")
            self.assertEqual(load("darwin", "arm64").Egress("auto").candidates, [None])
            self.assertEqual(load("linux", "aarch64").Egress("auto").candidates, [None])
            self.assertEqual(self.ios.Egress("pdp_ip3").candidates, ["pdp_ip3"])
            self.assertEqual(self.ios.Egress("none").candidates, [None])

    def test_sockets_are_tied_to_the_interface(self):
        with mock.patch.object(self.ios.socket, "socket", FakeSocket), mock.patch.object(
            self.ios.socket, "if_nametoindex", return_value=7
        ):
            four = self.ios.open_socket("pdp_ip0", 4, socket.SOCK_STREAM)
            six = self.ios.open_socket("pdp_ip0", 6, socket.SOCK_DGRAM)
            free = self.ios.open_socket(None, 4, socket.SOCK_STREAM)
        self.assertEqual((four.family, four.options), (socket.AF_INET, [(socket.IPPROTO_IP, 25, 7)]))
        self.assertEqual((six.family, six.options), (socket.AF_INET6, [(socket.IPPROTO_IPV6, 125, 7)]))
        self.assertEqual(free.options, [])

    def test_wifi_address(self):
        def ioctl(_, request, argument):
            self.assertEqual(argument[:4], b"en0\0")
            last = {0xC0206921: [192, 168, 49, 50], 0xC0206925: [255, 255, 255, 0]}[request]
            return argument[:16] + bytes([16, 2, 0, 0, *last]) + argument[24:]  # Darwin: length, family, port, address

        with mock.patch.object(self.ios, "fcntl", SimpleNamespace(ioctl=ioctl)):
            self.assertEqual(str(self.ios.interface_address("en0")), "192.168.49.50/24")

    def test_wifi_without_address(self):
        for number, expected in ((errno.EADDRNOTAVAIL, (None, True)), (errno.EPERM, (None, False))):
            fake = SimpleNamespace(ioctl=mock.Mock(side_effect=OSError(number, "failed")))
            with mock.patch.object(self.ios, "fcntl", fake):
                server = self.ios.Server(0, "123456", self.ios.Egress("none"))
            self.assertEqual((server.wifi, server.wifi_known), expected)
        with mock.patch.object(self.ios, "fcntl", None):
            server = self.ios.Server(0, "123456", self.ios.Egress("none"))
        self.assertFalse(server.wifi_known)

    def egress(self, routes, answering=()):
        """An automatic egress; routes: interface -> (IPv4, IPv6) address, may be changed later."""

        def source_address(interface, destination):
            return routes.get(interface, (None, None))[destination.version == 6]

        async def answers(interface, server):
            return interface in answering

        for name, fake in (("source_address", source_address), ("answers", answers)):
            patch = mock.patch.object(self.ios, name, fake)
            patch.start()
            self.addCleanup(patch.stop)
        return self.ios.Egress("auto")

    def test_first_interface_with_a_route(self):
        routes = {"pdp_ip1": (None, "2001:db8::1"), "pdp_ip2": ("10.0.0.2", None)}
        egress = self.egress(routes)
        self.assertEqual((egress.interface, egress.v4, egress.v6), ("pdp_ip1", None, "2001:db8::1"))
        routes["pdp_ip0"] = ("10.0.0.1", None)
        egress.refresh()
        self.assertEqual((egress.interface, egress.up), ("pdp_ip0", True))
        routes.clear()
        egress.refresh()
        self.assertEqual((egress.interface, egress.up), ("pdp_ip0", False))  # still tied to cellular

    async def test_interface_that_does_not_answer_is_passed_over(self):
        routes = {"pdp_ip0": (None, "2001:db8::1"), "pdp_ip1": ("10.0.0.2", None)}
        egress = self.egress(routes, answering=["pdp_ip1"])
        self.assertEqual(egress.interface, "pdp_ip0")
        await egress.settle()
        self.assertEqual(egress.interface, "pdp_ip1")
        egress.refresh()
        self.assertEqual(egress.interface, "pdp_ip1")
        del routes["pdp_ip1"]
        egress.refresh()
        self.assertEqual(egress.interface, "pdp_ip0")

    async def test_nothing_answers(self):
        """For example when the app is not allowed to use cellular."""
        answering = []
        egress = self.egress({"pdp_ip0": ("10.0.0.1", None)}, answering)
        self.assertTrue(egress.up)
        await egress.settle()
        self.assertEqual((egress.interface, egress.up), ("pdp_ip0", False))
        answering.append("pdp_ip0")
        await egress.settle()
        self.assertTrue(egress.up)

    async def test_one_dns_server_is_enough(self):
        async def answers(interface, server):
            return server == self.ios.DNS_SERVERS[1]

        egress = self.egress({"pdp_ip0": ("10.0.0.1", None)})
        with mock.patch.object(self.ios, "answers", answers):
            await egress.settle()
        self.assertTrue(egress.up)

    def test_out_of_descriptors_changes_nothing(self):
        egress = self.egress({"pdp_ip0": ("10.0.0.1", None)})
        with mock.patch.object(self.ios, "source_address", side_effect=OSError(errno.EMFILE, "too many")):
            egress.refresh()
        self.assertEqual((egress.interface, egress.v4), ("pdp_ip0", "10.0.0.1"))


@unittest.skipUnless(hl.DARWIN, "needs macOS or iOS")
class DarwinTest(unittest.IsolatedAsyncioTestCase):
    """The real system calls that macOS shares with iOS."""

    def test_interface_address(self):
        self.assertEqual(str(hl.interface_address("lo0")), "127.0.0.1/8")
        self.assertEqual(hl.interface_with("127.0.0.1"), "lo0")
        with self.assertRaises(OSError):
            hl.interface_address("nosuch0")

    async def test_tied_socket(self):
        with socket.create_server(("127.0.0.1", 0)) as listener:
            with hl.open_socket("lo0", 4, socket.SOCK_STREAM) as sock:
                await within(asyncio.get_running_loop().sock_connect(sock, listener.getsockname()))

    def test_route_check(self):
        self.assertEqual(hl.source_address("lo0", IP("127.0.0.1")), "127.0.0.1")
        self.assertIsNone(hl.source_address("nosuch0", IP("1.1.1.1")))

    def test_only_routes_of_the_interface_count(self):
        internet = IP("1.1.1.1")
        address = hl.source_address(None, internet)
        if address is None:
            self.skipTest("no network")
        self.assertEqual(hl.source_address(hl.interface_with(address), internet), address)
        self.assertIsNone(hl.source_address("gif0", internet))  # every Mac has it, and it leads nowhere


@unittest.skipUnless(sys.platform == "linux", "needs Linux")
class LinuxTest(unittest.TestCase):
    def test_interface_address(self):
        self.assertEqual(str(hl.interface_address("lo")), "127.0.0.1/8")
        self.assertEqual(hl.interface_with("127.0.0.1"), "lo")
        self.assertIsNone(hl.interface_with("203.0.113.77"))

    def test_route_check(self):
        self.assertEqual(hl.source_address("lo", IP("127.0.0.1")), "127.0.0.1")
        self.assertIsNone(hl.source_address("nosuch0", IP("1.1.1.1")))

    def test_no_borrowed_address(self):
        with mock.patch.object(hl, "interface_address", return_value=None):
            self.assertIsNone(hl.source_address("lo", IP("127.0.0.1")))


class ScreenTest(unittest.TestCase):
    def test_status_line(self):
        output = io.StringIO()
        phone = os.terminal_size((12, 9))
        with mock.patch("sys.stdout", output), mock.patch("shutil.get_terminal_size", return_value=phone):
            screen = hl.Screen()
            screen.status("연결 123 받기")
            screen.status("연결")
            screen.line("끝")
        self.assertEqual(output.getvalue(), "\r연결 123 받" + "\r연결" + " " * 7 + "\r    \r끝\n")

    def test_terminal_without_a_size(self):
        output = io.StringIO()
        unknown = os.terminal_size((0, 0))
        with mock.patch("sys.stdout", output), mock.patch("shutil.get_terminal_size", return_value=unknown):
            hl.Screen().status("x" * 50)
        self.assertEqual(output.getvalue(), "\r" + "x" * 39)

    def test_broken_output_is_ignored(self):
        broken = mock.Mock()
        broken.write.side_effect = BrokenPipeError
        with mock.patch("sys.stdout", broken):
            hl.Screen().line("x")

    def test_everything_fits_a_phone(self):
        server = hl.Server(0, "123456", hl.Egress("none"))
        egress = SimpleNamespace(interface="pdp_ip0", up=True)
        texts = hl.describe_egress(egress) + hl.describe_egress(SimpleNamespace(interface="pdp_ip0", up=False))
        texts += hl.describe_egress(SimpleNamespace(interface=None, up=True))
        for known, wifi in ((False, None), (True, None), (True, "169.254.3.4/16"), (True, "192.168.249.250/24")):
            server.wifi_known, server.wifi = known, wifi and ipaddress.ip_interface(wifi)
            texts += hl.describe_wifi(server)
        server.refused = time.monotonic()
        texts += hl.describe_guard(server)
        for text in texts:
            self.assertLessEqual(hl.width(text), 40, text)


class CodeTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.missing, self.good = os.path.join(folder.name, "no", "code.json"), os.path.join(folder.name, "code.json")

    def test_made_once_and_kept(self):
        code = hl.pairing_code(None, [self.missing, self.good])
        self.assertRegex(code, "^[0-9]{6}$")
        self.assertEqual(hl.pairing_code(None, [self.missing, self.good]), code)
        self.assertEqual(hl.pairing_code("111222", [self.missing, self.good]), "111222")
        self.assertEqual(hl.pairing_code(None, [self.missing, self.good]), "111222")

    def test_damaged_file(self):
        for content in ("", "{", "[]", "7", '{"code": 123456}', '{"code": "12345"}', '{"code": "12345x"}', "{}"):
            with open(self.good, "w") as file:
                file.write(content)
            self.assertIsNone(hl.saved_code(self.good), content)
        hl.pairing_code("123456", [self.good])
        with open(self.good) as file:
            self.assertEqual(json.load(file), {"code": "123456"})

    def test_nowhere_to_save(self):
        self.assertRegex(hl.pairing_code(None, [self.missing]), "^[0-9]{6}$")


class ProgramTest(unittest.TestCase):
    """The script as the user starts it."""

    def run_script(self, *arguments):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        os.mkdir(os.path.join(home.name, "Documents"))
        script = shutil.copy(SCRIPT, home.name)  # the code may also be saved next to the script
        process = subprocess.Popen(
            [sys.executable, script, "--listen", "127.0.0.1", *arguments],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            env={**os.environ, "HOME": home.name, "PYTHONIOENCODING": "utf-8"},
        )
        self.addCleanup(process.stdout.close)
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        return process, os.path.join(home.name, "Documents", ".hiddenlink.json")

    def free_port(self):
        with socket.create_server(("127.0.0.1", 0)) as sock:
            return str(sock.getsockname()[1])

    def wait_until_ready(self, process):
        for line in process.stdout:
            if "Ctrl-C" in line.decode():
                return
        self.fail("the server did not start")

    def test_start_and_stop(self):
        port = self.free_port()
        process, file = self.run_script("--port", port, "--egress", "lo")  # no way out there
        self.wait_until_ready(process)
        with open(file) as saved:
            code = json.load(saved)["code"]
        with socket.create_connection(("127.0.0.1", int(port)), 5) as client:
            client.sendall(HELLO + b"\x01\x03tab\x06" + code.encode())
            with client.makefile("rb") as answers:
                self.assertEqual(answers.read(4), LOGGED_IN)
            second, _ = self.run_script("--port", port, "--egress", "lo")
            output = second.communicate(timeout=10)[0].decode()
            self.assertEqual(second.returncode, 1, output)
            self.assertIn("시작하지 못했습니다", output)
            process.send_signal(signal.SIGINT)
            self.assertIn("껐습니다", process.communicate(timeout=10)[0].decode())
            self.assertEqual(process.returncode, 0)
        with socket.create_server(("127.0.0.1", int(port))):
            pass

    def test_too_many_wrong_codes_are_shown(self):
        port = self.free_port()
        process, _ = self.run_script("--port", port, "--egress", "lo", "--code", "123456")
        self.wait_until_ready(process)
        clients = []
        for number in range(hl.WRONG_CODES + 3):
            clients.append(socket.create_connection(("127.0.0.1", int(port)), 5))
            clients[-1].sendall(HELLO + b"\x01\x03tab\x06%06d" % number)
        for client in clients:
            with client, client.makefile("rb") as answers:
                self.assertIn(answers.read(), (b"\x05\x02\x01\x01", b"\x05\x02"))
        time.sleep(2 * hl.TICK + 1)
        process.send_signal(signal.SIGINT)
        output = process.communicate(timeout=10)[0].decode()
        self.assertEqual(output.count("틀린 코드가 너무 많이 들어왔습니다"), 1, output)

    def test_bad_arguments(self):
        for arguments in (["--code", "12345"], ["--code", "abcdef"], ["--port", "0"], ["--listen", "phone"]):
            process, _ = self.run_script(*arguments)
            output = process.communicate(timeout=10)[0].decode()
            self.assertEqual(process.returncode, 2, output)


if __name__ == "__main__":
    unittest.main()
