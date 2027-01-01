#!/usr/bin/env python3
"""End-to-end test of a running HL-SOCKS server (CLI, simulator app or any other).

The targets are small servers in this process. They listen on the machine's own
network address, because the server must refuse loopback destinations.
"""
import argparse
import collections
import contextlib
import hashlib
import ipaddress
import os
import queue
import random
import resource
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
import traceback

MAGIC_NAME = "sp.v2.udp-over-tcp.arpa"
FRAMED = 0x81
TIMEOUT = 15
NETMASK = "255.255.255.240"


# Targets

class TcpTarget:
    def __init__(self, handler):
        self.listener = socket.create_server((options.target_ip, 0), backlog=512)
        self.port = self.listener.getsockname()[1]
        self.handler = handler
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            connection, _ = self.listener.accept()
            connection.settimeout(120)  # Some connections are left alone for more than a minute.
            threading.Thread(target=self.serve, args=(connection,), daemon=True).start()

    def serve(self, connection):
        with connection:
            try:
                self.handler(connection)
            except OSError:
                pass


def echo(connection):
    while data := connection.recv(65536):
        connection.sendall(data)


def digest_after_eof(connection):
    connection.sendall(digest_of(connection).encode())


def udp_target():
    """Echoes every datagram, prefixed with the source port it came from."""
    server = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    server.bind((options.target_ip, 0))

    def serve():
        while True:
            data, source = server.recvfrom(65535)
            server.sendto(struct.pack(">H", source[1]) + data, source)

    threading.Thread(target=serve, daemon=True).start()
    return server.getsockname()[1]


# Client side

def receive(connection, length):
    data = b""
    while len(data) < length:
        part = connection.recv(length - len(data))
        if not part:
            raise EOFError(f"closed after {len(data)} of {length} bytes: {data!r}")
        data += part
    return data


def expect_closed(connection):
    data = connection.recv(100)
    assert data == b"", f"expected end of stream, got {data!r}"


def digest_of(connection):
    digest = hashlib.sha256()
    while data := connection.recv(65536):
        digest.update(data)
    return digest.hexdigest()


def address(host, port, types=(1, 4, 3)):
    try:
        ip = ipaddress.ip_address(host)
        return bytes([types[0 if ip.version == 4 else 1]]) + ip.packed + struct.pack(">H", port)
    except ValueError:
        return bytes([types[2], len(host)]) + host.encode() + struct.pack(">H", port)


def frame(host, port, payload):
    return address(host, port, types=(0, 1, 2)) + struct.pack(">H", len(payload)) + payload


def credentials(code=None, user="tab"):
    code = code or options.code
    return bytes([1, len(user)]) + user.encode() + bytes([len(code)]) + code.encode()


def request(host, port, command=1):
    return bytes([5, command, 0]) + address(host, port)


def connect(host=None):
    return socket.create_connection((host or options.server[0], options.server[1]), timeout=TIMEOUT)


def signed_in(server=None):
    connection = connect(server)
    connection.sendall(b"\5\1\2")
    assert receive(connection, 2) == b"\5\2"
    connection.sendall(credentials())
    assert receive(connection, 2) == b"\1\0"
    return connection


def reply(connection):
    answer = receive(connection, 10)
    assert answer[0] == 5 and answer[2:] == bytes([0, 1, 0, 0, 0, 0, 0, 0]), answer
    return answer[1]


def open_tunnel(host, port, command=1, server=None):
    connection = signed_in(server)
    connection.sendall(request(host, port, command))
    result = reply(connection)
    assert result == 0, f"reply {result}"
    return connection


def expect_refusal(host, port, *replies, command=1):
    with signed_in() as connection:
        connection.sendall(request(host, port, command))
        result = reply(connection)
        assert result in replies, f"{host}:{port} gave reply {result}, not {replies}"
        expect_closed(connection)


# Tests

def test_handshake_byte_by_byte():
    port = TcpTarget(echo).port
    with connect() as connection:
        connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        for message, length in [(b"\5\2\0\2", 2), (credentials(), 2), (request(options.target_ip, port), 10)]:
            for byte in message:
                connection.sendall(bytes([byte]))
                time.sleep(0.002)
            answer = receive(connection, length)
            assert answer[1] in (0, 2), answer
        connection.sendall(b"hello")
        assert receive(connection, 5) == b"hello"


def test_pipelined_handshake_with_data():
    port = TcpTarget(echo).port
    with connect() as connection:
        connection.sendall(b"\5\1\2" + credentials() + request(options.target_ip, port) + b"early")
        assert receive(connection, 4) == b"\5\2\1\0"
        assert reply(connection) == 0
        assert receive(connection, 5) == b"early"


def test_pipelined_handshake_with_data_and_fin():
    port = TcpTarget(digest_after_eof).port
    with connect() as connection:
        connection.sendall(b"\5\1\2" + credentials() + request(options.target_ip, port) + b"early")
        connection.shutdown(socket.SHUT_WR)
        assert receive(connection, 4) == b"\5\2\1\0"
        assert reply(connection) == 0
        assert receive(connection, 64).decode() == hashlib.sha256(b"early").hexdigest()
        expect_closed(connection)


def test_method_without_password_is_refused():
    with connect() as connection:
        connection.sendall(b"\5\1\0")
        assert receive(connection, 2) == b"\5\xff"
        expect_closed(connection)


def test_other_protocols_are_closed():
    for greeting in (b"\4\1\0\x50\1\1\1\1\0", b"GET / HTTP/1.1\r\n\r\n"):
        with connect() as connection:
            connection.sendall(greeting)
            expect_closed(connection)


def test_wrong_credentials():
    wrong = f"{(int(options.code) + 1) % 1000000:06d}"
    for message in (credentials(code=wrong), credentials(user="root"), credentials(code="1")):
        with connect() as connection:
            connection.sendall(b"\5\1\2" + message)
            assert receive(connection, 4) == b"\5\2\1\1"
            start = time.monotonic()
            expect_closed(connection)
            assert 0.5 < time.monotonic() - start < 3, "should close after about a second"


def test_unknown_command_and_address_type():
    expect_refusal(options.target_ip, 80, 7, command=2)
    expect_refusal(options.target_ip, 80, 7, command=3)
    with signed_in() as connection:
        connection.sendall(b"\5\1\0\x09" + bytes(20))
        assert reply(connection) == 8
        expect_closed(connection)


def test_local_destinations_are_not_allowed():
    for host in ("127.0.0.1", "0.0.0.0", "169.254.1.1", "224.0.0.1",
                 "::1", "::", "fe80::1", "ff02::1", "::ffff:127.0.0.1"):
        expect_refusal(host, 80, 2)
    for name in ("localhost", "printer.local"):
        expect_refusal(name, 80, 2, 4)
    # An address written in the domain slot.
    with signed_in() as connection:
        connection.sendall(b"\5\1\0\3\x05127.1" + struct.pack(">H", 80))
        assert reply(connection) in (2, 4)


def test_connect_failures():
    with socket.create_server((options.target_ip, 0)) as listener:
        closed_port = listener.getsockname()[1]
    expect_refusal(options.target_ip, closed_port, 5)
    expect_refusal("does-not-exist.invalid", 80, 4)


def test_client_finishes_first():
    port = TcpTarget(digest_after_eof).port
    data = os.urandom(300_000)
    with open_tunnel(options.target_ip, port) as connection:
        connection.sendall(data)
        connection.shutdown(socket.SHUT_WR)
        assert receive(connection, 64).decode() == hashlib.sha256(data).hexdigest()
        expect_closed(connection)


def test_target_finishes_first():
    received = []
    done = threading.Event()

    def goodbye_then_listen(connection):
        connection.sendall(b"bye")
        connection.shutdown(socket.SHUT_WR)
        received.append(digest_of(connection))
        done.set()

    data = os.urandom(300_000)
    with open_tunnel(options.target_ip, TcpTarget(goodbye_then_listen).port) as connection:
        assert receive(connection, 3) == b"bye"
        expect_closed(connection)
        time.sleep(0.3)
        connection.sendall(data)
        connection.shutdown(socket.SHUT_WR)
        assert done.wait(TIMEOUT), "the target never saw the end of the stream"
    assert received == [hashlib.sha256(data).hexdigest()]


def test_nothing_is_lost_when_one_side_finishes_early():
    """The rest of the data and its end reach the server while it still holds unread data."""
    data = os.urandom(3_000_000)
    digest = hashlib.sha256(data).hexdigest()

    def answer_after_eof(connection):
        digest_of(connection)
        connection.sendall(data)

    with open_tunnel(options.target_ip, TcpTarget(answer_after_eof).port) as connection:
        connection.shutdown(socket.SHUT_WR)
        time.sleep(1)
        assert digest_of(connection) == digest, "the answer was cut"

    received = []
    done = threading.Event()

    def finish_then_read_late(connection):
        connection.shutdown(socket.SHUT_WR)
        time.sleep(1)
        received.append(digest_of(connection))
        done.set()

    with open_tunnel(options.target_ip, TcpTarget(finish_then_read_late).port) as connection:
        expect_closed(connection)
        connection.sendall(data)
    assert done.wait(TIMEOUT) and received == [digest], "the upload was cut"


def test_bulk_in_both_directions():
    block = os.urandom(1 << 20)
    size = 32

    def send_blocks(connection):
        for _ in range(size):
            connection.sendall(block)
        connection.shutdown(socket.SHUT_WR)

    received = []

    def send_and_receive(connection):
        sender = threading.Thread(target=send_blocks, args=(connection,))
        sender.start()
        received.append(digest_of(connection))
        sender.join()

    start = time.monotonic()
    with open_tunnel(options.target_ip, TcpTarget(send_and_receive).port) as connection:
        send_and_receive(connection)
    seconds = time.monotonic() - start
    assert received == [hashlib.sha256(block * size).hexdigest()] * 2
    print(f"       {size} MiB each way in {seconds:.2f} s, {2 * size * 8.39 / seconds:.0f} Mbit/s")


def test_slow_reader_slows_the_sender():
    sent = [0]
    block = bytes(65536)
    total = 2048 * len(block)

    def send(connection):
        while sent[0] < total:
            connection.sendall(block)
            sent[0] += len(block)

    with open_tunnel(options.target_ip, TcpTarget(send).port) as connection:
        time.sleep(3)
        waiting = sent[0]
        assert waiting < total / 2, f"{waiting} bytes were buffered without a reader"
        count = 0
        while data := connection.recv(1 << 20):
            count += len(data)
        assert count == total, f"{count} of {total} bytes"
    print(f"       {waiting >> 10} KiB sent before the client started to read")


def test_broken_transfer_does_not_look_finished():
    def reset(connection):
        receive(connection, 1)
        connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))

    with open_tunnel(options.target_ip, TcpTarget(reset).port) as connection:
        connection.sendall(b"x")
        try:
            connection.recv(1)
        except ConnectionResetError:
            return
    raise AssertionError("the reset arrived as a normal end")


def test_many_connections():
    port = TcpTarget(echo).port
    connections = [open_tunnel(options.target_ip, port) for _ in range(80)]
    for number, connection in enumerate(connections):
        connection.sendall(struct.pack(">I", number) * 1000)
    for number, connection in enumerate(connections):
        assert receive(connection, 4000) == struct.pack(">I", number) * 1000
        connection.close()


# Connections with the data in frames, for ways that cannot carry the end of one direction

def framed(data, end=True):
    """Frames of random length, up to the longest one that is allowed. The empty frame is the end of the direction."""
    frames = []
    while data:
        size = random.choice([1, random.randint(1, 65536), 65536])
        frames.append(struct.pack(">I", len(data[:size])) + data[:size])
        data = data[size:]
    return b"".join(frames) + (bytes(4) if end else b"")


def receive_frames(connection):
    """Everything up to the end of the direction. It is an error if the connection ends before that."""
    data = bytearray()
    while length := struct.unpack(">I", receive(connection, 4))[0]:
        assert length <= 65536, f"a frame of {length} bytes"
        data += receive(connection, length)
    return bytes(data)


def test_framed_client_finishes_first():
    port = TcpTarget(digest_after_eof).port
    data = os.urandom(300_000)
    with open_tunnel(options.target_ip, port, FRAMED) as connection:
        connection.sendall(framed(data))
        assert receive_frames(connection).decode() == hashlib.sha256(data).hexdigest()
        start = time.monotonic()
        expect_closed(connection)
        assert time.monotonic() - start < 3, "both directions have ended, so nothing is left to wait for"


def test_framed_target_finishes_first():
    received = queue.Queue()

    def goodbye_then_listen(connection):
        connection.sendall(b"bye")
        connection.shutdown(socket.SHUT_WR)
        time.sleep(1)
        received.put(digest_of(connection))

    data = os.urandom(3_000_000)
    with open_tunnel(options.target_ip, TcpTarget(goodbye_then_listen).port, FRAMED) as connection:
        assert receive_frames(connection) == b"bye"
        connection.sendall(framed(data))
        # Both directions have ended, so this device leaves at once. The target still reads.
    assert received.get(timeout=TIMEOUT) == hashlib.sha256(data).hexdigest(), "the upload was cut"


def test_framed_early_data_and_nothing():
    for data in (b"", b"early", os.urandom(200_000)):
        with connect() as connection:
            target = request(options.target_ip, TcpTarget(digest_after_eof).port, FRAMED)
            connection.sendall(b"\5\1\2" + credentials() + target + framed(data))
            assert receive(connection, 4) == b"\5\2\1\0"
            assert reply(connection) == 0
            assert receive_frames(connection).decode() == hashlib.sha256(data).hexdigest()
            expect_closed(connection)
    with open_tunnel(options.target_ip, TcpTarget(digest_of).port, FRAMED) as connection:
        connection.sendall(bytes(4))
        assert receive_frames(connection) == b""
        expect_closed(connection)


def test_framed_byte_by_byte():
    with open_tunnel(options.target_ip, TcpTarget(echo).port, FRAMED) as connection:
        connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        for number, byte in enumerate(b"\0\0\0\3abc\0\0\0\1d"):
            connection.sendall(bytes([byte]))
            time.sleep(0.002)
            if number == 4:  # the first byte of a frame does not wait for the others
                assert receive(connection, 5) == b"\0\0\0\1a"
        connection.sendall(bytes(4))
        assert receive_frames(connection) == b"bcd"
        expect_closed(connection)


def test_framed_bulk_in_both_directions():
    data = os.urandom(32 << 20)

    def send_and_receive(connection):
        sender = threading.Thread(target=lambda: (connection.sendall(data), connection.shutdown(socket.SHUT_WR)))
        sender.start()
        received.put(digest_of(connection))
        sender.join()

    received = queue.Queue()
    frames = framed(data)
    start = time.monotonic()
    with open_tunnel(options.target_ip, TcpTarget(send_and_receive).port, FRAMED) as connection:
        sender = threading.Thread(target=connection.sendall, args=(frames,))
        sender.start()
        assert receive_frames(connection) == data
        sender.join()
        expect_closed(connection)
    seconds = time.monotonic() - start
    assert received.get(timeout=TIMEOUT) == hashlib.sha256(data).hexdigest()
    print(f"       {len(data) >> 20} MiB each way in {seconds:.2f} s, {2 * len(data) * 8 / 1e6 / seconds:.0f} Mbit/s")


def test_framed_broken_upload_does_not_look_finished():
    """What the target sees when the device breaks off or does not keep to the format."""
    endings = queue.Queue()

    def report_the_ending(connection):
        try:
            digest_of(connection)
        except ConnectionResetError:
            return endings.put("reset")
        # The device has finished its direction. Has it left in the meantime?
        for _ in range(60):
            if connection.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR):
                return endings.put("reset")
            time.sleep(0.05)
        endings.put("end")

    port = TcpTarget(report_the_ending).port
    for name, data in [("no end", framed(b"half", end=False)),
                       ("half a frame", b"\0\0\0\7half"),
                       ("left before the answer", framed(b"whole")),
                       ("too long", b"\0\1\0\1"),
                       ("data after the end", framed(b"whole") + b"\0")]:
        with open_tunnel(options.target_ip, port, FRAMED) as connection:
            connection.sendall(data)
            time.sleep(0.2)
            if name in ("too long", "data after the end"):
                try:
                    assert connection.recv(100) == b"", name
                except ConnectionResetError:
                    pass
        ending = endings.get(timeout=TIMEOUT)
        assert ending == "reset", f"{name}: the target saw a normal {ending}"


def test_early_break_does_not_look_finished():
    """The device breaks off within the few milliseconds in which the phone connects to the target and forwards the
    first bytes. A connection without a single byte may end normally, because the system does not always reset one
    that it was still opening."""
    endings = queue.Queue()

    def report_the_ending(connection):
        length = 0
        try:
            while part := connection.recv(65536):
                length += len(part)
            endings.put(("end", length))
        except ConnectionResetError:
            endings.put(("reset", length))

    port = TcpTarget(report_the_ending).port
    for command, data in [(1, b"half"), (FRAMED, framed(b"half", end=False))]:
        for number in range(200):
            with connect() as connection:
                connection.sendall(b"\5\1\2" + credentials() + request(options.target_ip, port, command) + data)
                assert receive(connection, 4) == b"\5\2\1\0"
                time.sleep(number % 10 * 0.0003)
                connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        time.sleep(1)
        seen = [endings.get() for _ in range(endings.qsize())]
        assert ("reset", 4) in seen and ("end", 4) not in seen, f"command {command}: {collections.Counter(seen)}"


def test_framed_broken_download_does_not_look_finished():
    def reset(connection):
        connection.sendall(b"half")
        receive(connection, 1)
        connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))

    with open_tunnel(options.target_ip, TcpTarget(reset).port, FRAMED) as connection:
        assert receive(connection, 8) == b"\0\0\0\4half"
        connection.sendall(framed(b"x", end=False))
        try:
            data = connection.recv(100)
        except ConnectionResetError:
            data = b""
        assert data == b"", f"got {data!r} after the reset"


def test_framed_refusals():
    with socket.create_server((options.target_ip, 0)) as listener:
        closed_port = listener.getsockname()[1]
    expect_refusal(options.target_ip, closed_port, 5, command=FRAMED)
    expect_refusal("127.0.0.1", 80, 2, command=FRAMED)
    expect_refusal(MAGIC_NAME, 0, 7, command=FRAMED)
    for command in (0x80, 0x82):
        expect_refusal(options.target_ip, 80, 7, command=command)


# UDP

def test_udp_with_address_in_every_frame():
    ports = [udp_target(), udp_target()]
    with open_tunnel(MAGIC_NAME, 0) as connection:
        connection.sendall(b"\0" + address(options.target_ip, ports[0]))
        for number in range(20):
            port = ports[number % 2]
            payload = os.urandom(1 + 60 * number)
            connection.sendall(frame(options.target_ip, port, payload))
            head = frame(options.target_ip, port, bytes(len(payload) + 2))[:9]
            assert receive(connection, 9) == head
            assert receive(connection, len(payload) + 2)[2:] == payload


def test_udp_with_fixed_address():
    port = udp_target()
    with open_tunnel(MAGIC_NAME, 443) as connection:
        message = b"\1" + address(options.target_ip, port) + struct.pack(">H", 5) + b"hello"
        for byte in message:
            connection.sendall(bytes([byte]))
            time.sleep(0.002)
        assert receive(connection, 2) == struct.pack(">H", 7)
        assert receive(connection, 7)[2:] == b"hello"


def test_udp_flow_keeps_its_source_port():
    port = udp_target()
    with open_tunnel(MAGIC_NAME, 0) as connection:
        connection.sendall(b"\1" + address(options.target_ip, port))
        sources = set()
        for _ in range(5):
            connection.sendall(struct.pack(">H", 1) + b"x")
            sources.add(receive(connection, 5)[2:4])
        assert len(sources) == 1, sources


def test_udp_destinations_see_the_same_source_port():
    ports = [udp_target() for _ in range(4)]
    with open_tunnel(MAGIC_NAME, 0) as connection:
        connection.sendall(b"\0" + address("0.0.0.0", 0))
        sources = set()
        for port in ports * 2:
            connection.sendall(frame(options.target_ip, port, b"x"))
            sources.add(receive(connection, 9 + 3)[9:11])
        assert len(sources) == 1, sources


def bare_udp_socket():
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind((options.target_ip, 0))
    sock.settimeout(TIMEOUT)
    return sock


def test_a_peer_can_write_first():
    """Two peers that learned each other's port from a third one: how calls and games connect directly."""
    known, stranger = bare_udp_socket(), bare_udp_socket()
    with known, stranger, open_tunnel(MAGIC_NAME, 0) as connection:
        connection.sendall(b"\0" + address("0.0.0.0", 0) + frame(options.target_ip, known.getsockname()[1], b"x"))
        ours = known.recvfrom(100)[1]
        stranger.sendto(b"hello", ours)
        expected = frame(options.target_ip, stranger.getsockname()[1], b"hello")
        assert receive(connection, len(expected)) == expected


def test_a_stream_with_one_peer_hears_no_other():
    known, stranger = bare_udp_socket(), bare_udp_socket()
    with known, stranger, open_tunnel(MAGIC_NAME, 0) as connection:
        connection.sendall(b"\1" + address(options.target_ip, known.getsockname()[1]) + struct.pack(">H", 1) + b"x")
        ours = known.recvfrom(100)[1]
        stranger.sendto(b"stranger", ours)
        time.sleep(0.2)
        known.sendto(b"known", ours)
        assert receive(connection, 7) == struct.pack(">H", 5) + b"known"


def test_large_datagrams():
    port = udp_target()
    with open_tunnel(MAGIC_NAME, 0) as connection:
        connection.sendall(b"\0" + address("0.0.0.0", 0))
        for size in (1472, 9000):
            payload = os.urandom(size)
            connection.sendall(frame(options.target_ip, port, payload))
            assert receive(connection, 9 + 2 + size)[11:] == payload


def test_udp_goes_on_after_the_reader_was_slow():
    peer = bare_udp_socket()
    with peer, open_tunnel(MAGIC_NAME, 0) as connection:
        connection.sendall(b"\1" + address(options.target_ip, peer.getsockname()[1]) + struct.pack(">H", 1) + b"x")
        ours = peer.recvfrom(100)[1]
        for number in range(20000):  # 20 MB that nobody reads
            peer.sendto(bytes(1000), ours)
            if number % 50 == 0:
                time.sleep(0.001)
        time.sleep(0.5)
        received = 0
        connection.settimeout(1)
        try:
            while data := connection.recv(1 << 20):
                received += len(data)
        except TimeoutError:
            pass
        print(f"       {received >> 10} of {20000 * 1002 >> 10} KiB were kept for the reader")
        assert received % 1002 == 0, received
        connection.settimeout(TIMEOUT)
        peer.sendto(b"again", ours)
        assert receive(connection, 7) == struct.pack(">H", 5) + b"again"


def test_undeliverable_datagrams_are_dropped():
    port = udp_target()
    with open_tunnel(MAGIC_NAME, 0) as connection:
        connection.sendall(b"\0" + address("0.0.0.0", 0))
        connection.sendall(frame("127.0.0.1", port, b"local")
                           + frame(options.target_ip, 0, b"no port")
                           + frame(options.target_ip, port, bytes(65535))
                           + frame("does-not-exist.invalid", 53, b"no such name"))
        time.sleep(1)
        connection.sendall(frame(options.target_ip, port, b"good"))
        assert receive(connection, 9) == frame(options.target_ip, port, bytes(6))[:9]
        assert receive(connection, 6)[2:] == b"good"


def test_broken_udp_stream_is_closed():
    with open_tunnel(MAGIC_NAME, 0) as connection:
        connection.sendall(b"\0" + address("0.0.0.0", 0) + b"\7garbage")
        expect_closed(connection)


def test_idle_udp_stream_is_closed():
    port = udp_target()
    with open_tunnel(MAGIC_NAME, 0) as connection:
        connection.settimeout(140)
        connection.sendall(b"\1" + address(options.target_ip, port) + struct.pack(">H", 1) + b"x")
        receive(connection, 5)
        start = time.monotonic()
        expect_closed(connection)
        assert 115 < time.monotonic() - start < 130


def test_connect_timeout():
    with signed_in() as connection:
        connection.settimeout(20)
        start = time.monotonic()
        connection.sendall(request("192.0.2.1", 9))
        assert reply(connection) in (3, 4, 6)
        assert time.monotonic() - start < 13


def test_without_cellular_nothing_gets_out():
    port = TcpTarget(echo).port
    expect_refusal(options.target_ip, port, 3)
    with open_tunnel(MAGIC_NAME, 0) as connection:
        connection.settimeout(2)
        connection.sendall(b"\1" + address(options.target_ip, udp_target()) + struct.pack(">H", 1) + b"x")
        try:
            assert False, f"got {connection.recv(100)!r}"
        except socket.timeout:
            pass


def test_codes_cannot_be_guessed():
    """Afterwards the server listens to no code for ten minutes, neither to the right one nor to one that was wrong."""
    def answer_to(code):
        with connect() as connection:
            connection.sendall(b"\5\1\2")
            assert receive(connection, 2) == b"\5\2"
            connection.sendall(credentials(code))
            return connection.recv(2)

    wrong = [f"{number:06d}" for number in range(30) if number != int(options.code)]
    answers = [None] * len(wrong)

    def guess(place):
        answers[place] = answer_to(wrong[place])

    guesses = [threading.Thread(target=guess, args=(place,)) for place in range(len(wrong))]
    for thread in guesses:
        thread.start()
    for thread in guesses:
        thread.join()
    assert sorted(answers) == [b""] * (len(wrong) - 10) + [b"\1\1"] * 10, answers
    for code in options.code, wrong[answers.index(b"\1\1")]:
        assert answer_to(code) == b"", code


# The ways in. The hotspot is bridge100 here.

def bridge(*arguments):
    subprocess.run(["sudo", "ifconfig", "bridge100", *arguments], check=True)


@contextlib.contextmanager
def hotspot_at(address):
    bridge("create")
    try:
        bridge("inet", address, "netmask", NETMASK, "up")
        yield
    finally:
        bridge("destroy")


@contextlib.contextmanager
def entering_by_cable():
    """One connection stays, and others come and go all the time. Nothing may happen to them."""
    port = TcpTarget(echo).port
    finished = threading.Event()
    failures = []

    def keep_entering():
        while not finished.wait(0.01):
            try:
                open_tunnel(options.target_ip, port).close()
            except (AssertionError, EOFError, OSError) as error:
                failures.append(repr(error))

    with open_tunnel(options.target_ip, port) as connection:
        entering = threading.Thread(target=keep_entering)
        entering.start()
        try:
            yield connection
            assert is_alive(connection), "the connection that stayed was dropped"
        finally:
            finished.set()
            entering.join()
    assert not failures, f"{len(failures)} connections failed meanwhile: {failures[:3]}"


def is_alive(connection):
    try:
        connection.sendall(b"ping")
        return receive(connection, 4) == b"ping"
    except (EOFError, OSError):
        return False


def ask_for_the_code(server=None):
    """Like a tablet that does not know the code yet. It asks and leaves."""
    with connect(server) as visitor:
        visitor.sendall(b"\5\1\2")
        assert receive(visitor, 2) == b"\5\2"


def is_turned_away(server):
    """Whoever is not welcome gets no answer."""
    with connect(server) as stranger:
        try:
            return stranger.recv(1) == b""
        except ConnectionResetError:
            return True


def enter(server, port):
    """Whoever is welcome gets in at once, even right after the server got this address."""
    return open_tunnel(options.target_ip, port, server=server)


def test_connections_and_changing_addresses():
    """The tablet on the cable does not care about addresses. A connection from the hotspot belongs to the address
    that it came to. This may be gone for up to 60 s, and the other addresses do not matter."""
    endings = queue.Queue()

    def echo_until_dropped(connection):
        """This device cannot see that a connection was dropped after its address is gone, but the target can."""
        try:
            echo(connection)
        except ConnectionResetError:
            endings.put("reset")
        else:
            endings.put("end")

    block = os.urandom(1 << 16)
    size = 60

    def trickle(connection):
        """On its way when the address goes, and done soon after. A sleep takes up to 0.13 s on GitHub's Macs."""
        for _ in range(size):
            connection.sendall(block)
            time.sleep(0.05)
        connection.shutdown(socket.SHUT_WR)

    is_back = threading.Event()

    def push(connection):
        """The internet does not know whether the tablet is still there."""
        is_back.wait()
        time.sleep(10)
        connection.sendall(b"push")
        echo(connection)

    # Without anybody on the cable there is nobody left as soon as the address is gone. When it is back, so are its
    # connections. But the tablet may have left meanwhile: a connection counts for good once the tablet has sent something
    # through it, and before that until nothing came through it for 20 s. The numbers are in the log of the server.
    port = TcpTarget(echo).port
    with hotspot_at("172.20.10.1"), enter("172.20.10.1", TcpTarget(push).port) as quiet, enter("172.20.10.1", port) as talking:
        ask_for_the_code("172.20.10.1")
        time.sleep(2.5)  # The server looks at its addresses and tells its state once a second.
        bridge("inet", "172.20.10.1", "delete")
        time.sleep(2.5)
        bridge("inet", "172.20.10.1", "netmask", NETMASK)
        is_back.set()
        time.sleep(2.5)
        assert is_alive(talking)
        with enter("172.20.10.1", port):  # A new one counts, even if it never says a word.
            time.sleep(22.5)
            with open_tunnel(options.target_ip, port) as cable:  # What comes by cable says nothing about the hotspot.
                for _ in range(9):
                    time.sleep(1)
                    assert is_alive(cable)
                assert receive(quiet, 4) == b"push" and is_alive(quiet)
                time.sleep(2.5)
            time.sleep(2.5)
        bridge("inet", "172.20.10.1", "delete")
        time.sleep(2.5)

    port = TcpTarget(echo_until_dropped).port
    digests = queue.Queue()
    with entering_by_cable() as cable:
        assert is_turned_away(options.target_ip), "neither the cable nor the hotspot"
        with hotspot_at("172.20.10.1"):
            hotspot = enter("172.20.10.1", port)
            download = enter("172.20.10.1", TcpTarget(trickle).port)
            threading.Thread(target=lambda: digests.put(digest_of(download)), daemon=True).start()
            time.sleep(1.5)
            assert is_alive(cable) and is_alive(hotspot)
            bridge("inet", "172.20.10.1", "delete")
            time.sleep(3)
            assert is_alive(cable), "dropped with the address of the hotspot"
            bridge("inet", "172.20.10.1", "netmask", NETMASK)
            assert is_alive(hotspot), "dropped although the address came back"
            assert digests.get(timeout=TIMEOUT) == hashlib.sha256(block * size).hexdigest(), "the download was cut"
            assert endings.empty(), "dropped without a reason"

            # This device is somewhere else for a while. Then it has both addresses, and in the end the first one again.
            bridge("inet", "172.20.10.1", "delete")
            bridge("inet", "172.20.10.17", "netmask", NETMASK)
            time.sleep(2.5)  # Now only the tablet on the cable is here. This is in the log, too.
            elsewhere = enter("172.20.10.17", port)
            assert is_alive(cable) and is_alive(elsewhere)
            bridge("inet", "172.20.10.1", "netmask", NETMASK, "alias")
            assert is_alive(hotspot), "dropped because of another address"
            bridge("inet", "172.20.10.17", "delete")
            assert endings.get(timeout=75) == "reset", "kept although its address is gone for good"
            assert is_alive(cable) and is_alive(hotspot), "dropped with another address"
        time.sleep(1.5)
        assert is_alive(cable), "dropped with the hotspot"
    for connection in (hotspot, download, elsewhere):
        connection.close()


def test_a_tablet_that_left_with_its_address():
    """The iPhone still has another one, but the tablet did not come to that. The log of the server says so. Nobody has
    used these addresses before, or the server might still keep a connection for them."""
    with hotspot_at("172.20.10.33"):
        bridge("inet", "172.20.10.49", "netmask", NETMASK, "alias")
        with enter("172.20.10.49", TcpTarget(echo).port):
            time.sleep(2.5)
            bridge("inet", "172.20.10.49", "delete")
            time.sleep(2.5)


def test_who_came_by_cable_is_not_forgotten():
    """The iPhone may lose an address right after that. What the server says about its visitors is in its log.
    Nobody has come from the hotspot yet."""
    def try_a_wrong_code():
        with connect() as visitor:
            visitor.sendall(b"\5\1\2" + credentials("000000"))
            assert receive(visitor, 4) == b"\5\2\1\1"

    def log_in():
        open_tunnel(options.target_ip, port).close()

    port = TcpTarget(echo).port
    for visit in (ask_for_the_code, try_a_wrong_code, log_in):
        with hotspot_at("172.20.10.1"):
            time.sleep(2.5)
            visit()
        time.sleep(2.5)


def test_the_hotspot_is_closed_unless_asked():
    """The cable needs no switch, but the hotspot does."""
    with entering_by_cable(), hotspot_at("172.20.10.1"):
        for _ in range(8):  # The server looks at its addresses once a second.
            time.sleep(0.5)
            assert is_turned_away("172.20.10.1")


def flip_the_switch():
    os.kill(options.switch or options.open_switch, signal.SIGUSR1)
    time.sleep(0.5)  # until the signal has arrived


def test_the_switch_for_the_hotspot():
    """It takes effect at once and does nothing to the cable. What it cuts must not look finished."""
    port = TcpTarget(echo).port
    with entering_by_cable() as cable, hotspot_at("172.20.10.1"):
        assert is_turned_away("172.20.10.1")
        flip_the_switch()
        with enter("172.20.10.1", port) as hotspot:
            assert is_alive(hotspot) and is_alive(cable)
            flip_the_switch()
            hotspot.settimeout(2)
            try:
                assert False, f"not reset but {hotspot.recv(100)!r}"
            except ConnectionResetError:
                pass
        assert is_turned_away("172.20.10.1")
        assert is_alive(cable)


def test_who_comes_is_more_important_than_who_left():
    """There is room for 2048 connections. Those that wait for their address to come back do not take it from new ones."""
    port = TcpTarget(echo).port
    crowd = []
    with hotspot_at("172.20.10.1"):
        flip_the_switch()
        try:
            for _ in range(2048):
                crowd.append(connect("172.20.10.1"))
            assert is_turned_away("172.20.10.1"), "there is still room"
            bridge("inet", "172.20.10.1", "delete")
            bridge("inet", "172.20.10.17", "netmask", NETMASK)
            enter("172.20.10.17", port).close()
        finally:
            for connection in crowd:
                connection.close()
            flip_the_switch()


def test_turning_the_switch_off_is_no_loss():
    """The user did that. The log of the server must not say that the tablet is lost."""
    with hotspot_at("172.20.10.1"):
        flip_the_switch()
        with enter("172.20.10.1", TcpTarget(echo).port):
            time.sleep(1.5)  # The server tells its state once a second.
            flip_the_switch()


def test_the_switch_does_nothing_to_who_is_still_welcome():
    with open_tunnel(options.target_ip, TcpTarget(echo).port, server=options.target_ip) as connection:
        flip_the_switch()
        time.sleep(2.5)
        assert is_alive(connection), "dropped although it came by a way that is still open"


SLOW = [test_idle_udp_stream_is_closed, test_connect_timeout]
GUESSING = [test_codes_cannot_be_guessed]
NO_CELLULAR = [test_without_cellular_nothing_gets_out]
CABLE = [test_who_came_by_cable_is_not_forgotten, test_connections_and_changing_addresses,
         test_a_tablet_that_left_with_its_address]
CLOSED = [test_the_hotspot_is_closed_unless_asked]
SWITCH = [test_the_switch_for_the_hotspot, test_who_comes_is_more_important_than_who_left,
          test_turning_the_switch_off_is_no_loss]
OPEN_SWITCH = [test_the_switch_does_nothing_to_who_is_still_welcome]


def own_address():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
        probe.connect(("192.0.2.1", 9))
        return probe.getsockname()[0]


def host_and_port(text):
    host, _, port = text.rpartition(":")
    return host, int(port)


def main():
    global options
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server", type=host_and_port, default=("127.0.0.1", 7890), metavar="HOST:PORT")
    parser.add_argument("--code", required=True)
    parser.add_argument("--target-ip", help="address for the test targets (default: this machine's main address)")
    parser.add_argument("--slow", action="store_true", help="also run the tests that wait for timeouts")
    parser.add_argument("--no-cellular", action="store_true",
                        help="the server runs with --egress cellular on a machine without cellular")
    parser.add_argument("--cable", action="store_true",
                        help="only change the address: the server runs with --tethering --link bridge100 and knows nobody yet. "
                             "Uses sudo ifconfig")
    parser.add_argument("--closed-hotspot", action="store_true",
                        help="only enter from the hotspot: the server runs with --wifi --link bridge100. Uses sudo ifconfig")
    parser.add_argument("--switch", type=int, metavar="PID",
                        help="only flip the switch of the same server, which is process PID. Uses sudo ifconfig")
    parser.add_argument("--open-switch", type=int, metavar="PID",
                        help="only flip the switch of a server without --wifi and --tethering. After that it does not reach "
                             "this machine's targets any more")
    parser.add_argument("--guessing", action="store_true",
                        help="only try many codes: the server answers nobody new for ten minutes after that")
    options = parser.parse_args()
    options.target_ip = options.target_ip or own_address()
    resource.setrlimit(resource.RLIMIT_NOFILE, (4096, resource.getrlimit(resource.RLIMIT_NOFILE)[1]))

    if options.no_cellular:
        tests = NO_CELLULAR
    elif options.guessing:
        tests = GUESSING
    elif options.cable:
        tests = CABLE
    elif options.closed_hotspot:
        tests = CLOSED
    elif options.switch:
        tests = SWITCH
    elif options.open_switch:
        tests = OPEN_SWITCH
    else:
        tests = [test for name, test in globals().items()
                 if name.startswith("test_") and test not in NO_CELLULAR + GUESSING + CABLE + CLOSED + SWITCH + OPEN_SWITCH and (options.slow or test not in SLOW)]
    failures = 0
    for test in tests:
        try:
            test()
            print(f"ok     {test.__name__}", flush=True)
        except Exception:
            failures += 1
            print(f"FAILED {test.__name__}\n{traceback.format_exc()}", flush=True)
    print(f"{len(tests) - failures} of {len(tests)} passed")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
