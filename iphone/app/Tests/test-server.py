#!/usr/bin/env python3
"""End-to-end test of a running HL-SOCKS server (CLI, simulator app or any other).

The targets are small servers in this process. They listen on the machine's own
network address, because the server must refuse loopback destinations.
"""
import argparse
import hashlib
import ipaddress
import os
import socket
import struct
import sys
import threading
import time
import traceback

MAGIC_NAME = "sp.v2.udp-over-tcp.arpa"
TIMEOUT = 15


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
            connection.settimeout(60)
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


def connect():
    return socket.create_connection(options.server, timeout=TIMEOUT)


def signed_in():
    connection = connect()
    connection.sendall(b"\5\1\2")
    assert receive(connection, 2) == b"\5\2"
    connection.sendall(credentials())
    assert receive(connection, 2) == b"\1\0"
    return connection


def reply(connection):
    answer = receive(connection, 10)
    assert answer[0] == 5 and answer[2:] == bytes([0, 1, 0, 0, 0, 0, 0, 0]), answer
    return answer[1]


def open_tunnel(host, port):
    connection = signed_in()
    connection.sendall(request(host, port))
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
    """Afterwards the server listens to no code for ten minutes, not even to the right one."""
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
    assert answer_to(options.code) == b""


SLOW = [test_idle_udp_stream_is_closed, test_connect_timeout]
GUESSING = [test_codes_cannot_be_guessed]
NO_CELLULAR = [test_without_cellular_nothing_gets_out]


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
    parser.add_argument("--guessing", action="store_true",
                        help="only try many codes: the server answers nobody new for ten minutes after that")
    options = parser.parse_args()
    options.target_ip = options.target_ip or own_address()

    if options.no_cellular:
        tests = NO_CELLULAR
    elif options.guessing:
        tests = GUESSING
    else:
        tests = [test for name, test in globals().items()
                 if name.startswith("test_") and test not in NO_CELLULAR + GUESSING and (options.slow or test not in SLOW)]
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
