#!/usr/bin/env python3
"""End-to-end test of a running HL-SOCKS server (CLI, simulator app or any other).

The targets are small servers in this process. They listen on the machine's own
network address, because the server must refuse loopback destinations.

With --phone this script is the tablet on the link of AirDrop. There the server
finds the tablet by its name and makes the connections, and the tablet uses them.
"""
import argparse
import base64
import collections
import hashlib
import ipaddress
import os
import queue
import random
import select
import shlex
import signal
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
import traceback

MAGIC_NAME = "sp.v2.udp-over-tcp.arpa"
FRAMED = 0x81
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


# The tablet on the link of AirDrop

def new_key(folder, copied=b""):
    """A certificate with a new key, what the phone knows about it, and the certificate itself.

    Behind its own certificate the tablet also shows the copied one, whose key it does not have.
    """
    key, certificate = os.path.join(folder, "key.pem"), os.path.join(folder, "certificate.pem")

    def openssl(*arguments):
        return subprocess.run(["openssl", *arguments], check=True, capture_output=True).stdout

    openssl("ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", key)
    openssl("req", "-new", "-x509", "-key", key, "-subj", "/CN=tablet", "-days", "2", "-out", certificate)
    with open(certificate, "rb+") as file:
        own = file.read()
        file.write(copied)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_3
    context.num_tickets = 0
    context.load_cert_chain(certificate, key)
    point = openssl("ec", "-in", key, "-pubout", "-outform", "DER")[-65:]
    return context, hashlib.sha256(point).digest(), own


class Secured:
    """TLS on a connection that one thread can read while another one writes. That is too much for ssl.SSLSocket."""

    def __init__(self, connection, context):
        self.connection = connection
        self.incoming, self.outgoing = ssl.MemoryBIO(), ssl.MemoryBIO()
        self.tls = context.wrap_bio(self.incoming, self.outgoing, server_side=True)
        self.lock = threading.Lock()
        while not self.is_ready():
            self.wait_for_more()

    def __getattr__(self, name):
        return getattr(self.connection, name)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def is_ready(self):
        try:
            self.tls.do_handshake()
            return True
        except ssl.SSLWantReadError:
            return False
        finally:
            self.connection.sendall(self.outgoing.read())

    def wait_for_more(self):
        data = self.connection.recv(65536)
        with self.lock:
            if data:
                self.incoming.write(data)
            else:
                self.incoming.write_eof()

    def recv(self, size):
        while True:
            try:
                with self.lock:
                    return self.tls.read(size)
            except ssl.SSLWantReadError:
                self.wait_for_more()
            except (ssl.SSLZeroReturnError, ssl.SSLEOFError):
                return b""

    def sendall(self, data):
        for start in range(0, len(data), 65536):
            with self.lock:
                self.tls.write(data[start:start + 65536])
                records = self.outgoing.read()
            self.connection.sendall(records)


class Tablet:
    """Does with the connections of the phone what the engine does on a real tablet."""

    def __init__(self, copied=b""):
        with tempfile.TemporaryDirectory() as folder:
            self.context, pin, self.certificate = new_key(folder, copied)
        self.secret = os.urandom(32)
        self.link = "hiddenlink://tab?k=" + base64.urlsafe_b64encode(pin + self.secret).rstrip(b"=").decode()
        self.dials = []  # the times
        self.knows_the_phone = True
        self.hellos = 0
        self.listener = self.name = None
        self.spares = []  # the newest is the last
        self.arrived = threading.Condition()

    def appear(self):
        """At a new port and under a new name."""
        self.listener = socket.create_server(link_local_address(), family=socket.AF_INET6, backlog=128)
        self.listener.settimeout(0.2)
        threading.Thread(target=self.accept, args=(self.listener,), daemon=True).start()
        name, (address, port, *_) = "tab" + os.urandom(4).hex(), self.listener.getsockname()
        self.name = subprocess.Popen(["dns-sd", "-P", name, "_hiddenlink-tab._tcp", "local", str(port), f"{name}.local",
                                      address.partition("%")[0]], stdout=subprocess.DEVNULL)

    def hide(self):
        """The name disappears, as it does for a locked phone. The connections go on."""
        self.name.kill()
        self.name.wait()

    def disappear(self):
        self.hide()
        with self.arrived:
            self.listener.close()
            self.listener = None
        self.drop_all()

    def drop_all(self):
        with self.arrived:
            for connection in self.spares:
                connection.close()
            self.spares.clear()

    def accept(self, listener):
        while listener is self.listener:
            try:
                connection = listener.accept()[0]
            except TimeoutError:
                continue
            except OSError:
                return
            self.dials.append(time.monotonic())
            threading.Thread(target=self.greet, args=(connection, listener), daemon=True).start()

    def greet(self, connection, listener):
        try:
            connection.settimeout(TIMEOUT)
            connection = Secured(connection, self.context)
            hello = receive(connection, 33)
        except (EOFError, OSError):
            return connection.close()
        with self.arrived:
            self.hellos += 1
            if hello != b"\1" + self.secret or not self.knows_the_phone or listener is not self.listener:
                return connection.close()
            self.spares.append(connection)
            self.arrived.notify_all()

    def count(self):
        """The spare connections. The phone says nothing on them, so one that has something to read is closed."""
        with self.arrived:
            closed = select.select(self.spares, [], [], 0)[0]
            self.spares = [connection for connection in self.spares if connection not in closed]
            return len(self.spares)

    def take(self):
        """The newest one."""
        with self.arrived:
            assert self.arrived.wait_for(self.count, TIMEOUT), "the phone keeps no connection open"
            return self.spares.pop()


class Phone:
    """The program under test, if it has to know the tablet before it starts."""

    def __init__(self, command, tablet):
        arguments = [argument.replace("{tablet}", tablet.link) for argument in shlex.split(command)]
        self.process = subprocess.Popen(arguments, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.lines = []
        threading.Thread(target=self.listen, daemon=True).start()

    def listen(self):
        for line in self.process.stdout:
            self.lines.append(line.strip())

    def says(self, *words):
        """Is all of this in its last line about its state? The app in the simulator says nothing about it."""
        states = [line for line in self.lines if " tablet=" in line]
        return not states or all(word in states[-1] for word in words)

    def suspend(self, seconds):
        """As the system does with an app in the background. simctl only starts the app and says which process it is."""
        launched = [line for line in self.lines if line.startswith("app.hiddenlink.phone: ")]
        process = int(launched[0].split()[-1]) if launched else self.process.pid
        os.kill(process, signal.SIGSTOP)
        time.sleep(seconds)
        os.kill(process, signal.SIGCONT)

    def stop(self):
        self.process.terminate()
        print("\n".join(["The phone said:"] + [line for line in self.lines if " tablet=" not in line] + self.lines[-1:]))


def eventually(what, is_true, seconds=TIMEOUT):
    start = time.monotonic()
    while not is_true():
        assert time.monotonic() - start < seconds, f"not within {seconds} s: {what}"
        time.sleep(0.02)
    return time.monotonic() - start


def picture(name):
    if options.picture:
        subprocess.run(shlex.split(options.picture.replace("{}", name)), check=True, capture_output=True)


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
    if options.phone:
        return tablet.take()
    return socket.create_connection((host or options.server[0], options.server[1]), timeout=TIMEOUT)


def signed_in(server=None):
    connection = connect(server)
    if options.phone:  # They have already shown each other who they are.
        connection.sendall(b"\5\2\0\2")
        assert receive(connection, 2) == b"\5\0"
        return connection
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
        login = [] if options.phone else [(credentials(), 2)]
        for message, length in [(b"\5\2\0\2", 2), *login, (request(options.target_ip, port), 10)]:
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
        # TLS cannot tell us that nothing more will come. So the phone gives us 5 seconds to leave.
        limit = 8 if options.phone else 3
        assert time.monotonic() - start < limit, "both directions have ended, so nothing is left to wait for"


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


def test_framed_slow_reader_slows_the_sender():
    sent = [0]
    block = bytes(65536)
    total = 2048 * len(block)

    def send(connection):
        while sent[0] < total:
            connection.sendall(block)
            sent[0] += len(block)

    with open_tunnel(options.target_ip, TcpTarget(send).port, FRAMED) as connection:
        time.sleep(3)
        waiting = sent[0]
        assert waiting < total / 2, f"{waiting} bytes were buffered without a reader"
        assert len(receive_frames(connection)) == total
    print(f"       {waiting >> 10} KiB sent before the client started to read")


def test_framed_end_reaches_a_very_slow_reader():
    """The phone is through with a connection long before the device reads the rest."""
    data = os.urandom(300_000)  # The buffers on the way can hold this.
    with open_tunnel(options.target_ip, TcpTarget(lambda connection: connection.sendall(data)).port, FRAMED) as connection:
        connection.sendall(bytes(4))
        time.sleep(9)
        assert receive_frames(connection) == data
        expect_closed(connection)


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


def test_cable_connections_do_not_depend_on_the_address():
    """The tablet on the cable seems to be on this device, whatever happens to the hotspot, which is bridge100 here."""
    netmask = "255.255.255.240"
    endings = queue.Queue()

    def echo_until_dropped(connection):
        """This device cannot see that a connection was dropped after its address is gone, but the target can."""
        try:
            echo(connection)
        except ConnectionResetError:
            endings.put("reset")
        else:
            endings.put("end")

    port = TcpTarget(echo).port
    port_for_hotspot = TcpTarget(echo_until_dropped).port
    finished = threading.Event()
    failures = []

    def keep_entering():
        while not finished.wait(0.01):
            try:
                open_tunnel(options.target_ip, port).close()
            except (AssertionError, EOFError, OSError) as error:
                failures.append(repr(error))

    def bridge(*arguments):
        subprocess.run(["sudo", "ifconfig", "bridge100", *arguments], check=True)

    def is_alive(connection):
        try:
            connection.sendall(b"ping")
            return receive(connection, 4) == b"ping"
        except (EOFError, OSError):
            return False

    def enter(address):
        """The server looks at its addresses once a second and knows nobody from a new one before that."""
        for _ in range(50):
            try:
                return open_tunnel(options.target_ip, port_for_hotspot, server=address)
            except (EOFError, OSError):
                time.sleep(0.1)
        raise AssertionError(f"nobody listens at {address}")

    cable = open_tunnel(options.target_ip, port)
    entering = threading.Thread(target=keep_entering)
    entering.start()
    try:
        with connect(options.target_ip) as stranger:  # not from the cable
            try:
                expect_closed(stranger)
            except ConnectionResetError:
                pass
        bridge("create")
        try:
            bridge("inet", "172.20.10.1", "netmask", netmask, "up")
            hotspot = enter("172.20.10.1")
            time.sleep(1.5)  # The server also tells its state once a second.
            assert is_alive(cable) and is_alive(hotspot)
            assert endings.empty(), "dropped without a reason"
            bridge("inet", "172.20.10.1", "delete")
            bridge("inet", "172.20.10.3", "netmask", netmask)
            assert endings.get(timeout=TIMEOUT) == "reset"
            assert is_alive(cable), "dropped with the address of the hotspot"
            another_hotspot = enter("172.20.10.3")
            assert is_alive(cable) and is_alive(another_hotspot)
        finally:
            bridge("destroy")
        assert endings.get(timeout=TIMEOUT) == "reset"
        time.sleep(1.5)
        assert is_alive(cable), "dropped with the hotspot"
    finally:
        finished.set()
        entering.join()
    assert not failures, f"{len(failures)} connections failed meanwhile: {failures[:3]}"
    for connection in (cable, hotspot, another_hotspot):
        connection.close()


# On the link of AirDrop. These run in this order.

def test_only_the_paired_tablet_is_ours():
    """Another tablet has another key, even if it shows ours too. It learns nothing from the phone, and the phone leaves it alone."""
    assert phone.says("tablet=absent", "airdrop=searching")
    picture("searching")
    stranger = Tablet(copied=tablet.certificate)
    stranger.secret = tablet.secret
    stranger.appear()
    try:
        eventually("the phone looks at the stranger", lambda: stranger.dials, seconds=60)  # An app may still be starting.
        eventually("the phone tells its user", lambda: phone.says("airdrop=refused"))
        time.sleep(6)
        tablet.appear()
        seconds = eventually("spare connections to our tablet", lambda: tablet.count() == 24)
        print(f"       the tablet had 24 connections after {seconds:.1f} s")
        eventually("the phone tells its user", lambda: phone.says("airdrop=open"))
        # The system may dial a name in more than one way at once.
        assert stranger.dials[-1] - stranger.dials[0] < 1, f"dialed again: {stranger.dials}"
        assert stranger.hellos == 0, "the stranger was told our secret"
    finally:
        stranger.disappear()
        if not tablet.listener:
            tablet.appear()  # All other tests need it.


def test_there_are_always_spares():
    time.sleep(2)
    assert tablet.count() == 24, f"{tablet.count()} spare connections"
    hellos = tablet.hellos
    used = [tablet.take() for _ in range(10)]
    for connection in used:
        connection.sendall(b"\5")
    seconds = eventually("used ones are replaced", lambda: tablet.count() == 24)
    print(f"       10 used connections were replaced after {seconds * 1000:.0f} ms")
    time.sleep(1)
    assert tablet.count() == 24 and tablet.hellos == hellos + 10, f"{tablet.hellos - hellos} new connections"
    for connection in used:
        connection.close()
    port = TcpTarget(echo).port
    tunnels = [open_tunnel(options.target_ip, port) for _ in range(100)]
    for tunnel in tunnels:
        tunnel.close()
    eventually("used ones are replaced", lambda: tablet.count() == 24)


def test_the_tablet_needs_no_code():
    port = TcpTarget(digest_after_eof).port
    data = os.urandom(100_000)
    with connect() as connection:  # The engine sends everything at once when it knows the phone.
        connection.sendall(b"\5\1\0" + request(options.target_ip, port, FRAMED) + framed(data))
        assert receive(connection, 2) == b"\5\0"
        assert reply(connection) == 0
        assert receive_frames(connection).decode() == hashlib.sha256(data).hexdigest()
        expect_closed(connection)
    eventually("the tablet is there", lambda: phone.says("tablet=connected cable=false airdrop=open"))
    picture("connected")


def test_the_phone_answers_when_asked():
    """The tablet asks for the phone to know whether they hear each other."""
    try:
        subprocess.run(["dns-sd", "-B", "_hiddenlink._tcp", "local"], capture_output=True, timeout=3)
    except subprocess.TimeoutExpired as expired:
        assert b"HiddenLink" in (expired.output or b""), expired.output


def test_without_a_name_the_address_is_enough():
    tablet.hide()
    time.sleep(3)
    port = TcpTarget(echo).port
    for _ in range(3):
        tunnels = [open_tunnel(options.target_ip, port) for _ in range(30)]
        for tunnel in tunnels:
            tunnel.close()
    eventually("used ones are replaced", lambda: tablet.count() == 24)
    tablet.drop_all()
    seconds = eventually("lost ones are replaced", lambda: tablet.count() == 24)
    print(f"       everything was back {seconds:.1f} s after all connections broke")


def test_a_suspended_phone_starts_over():
    old = list(tablet.spares)
    phone.suspend(8)
    seconds = eventually("only new connections", lambda: tablet.count() == 24 and not set(old) & set(tablet.spares))
    print(f"       everything was new {seconds:.1f} s after the phone had been suspended")
    open_tunnel(options.target_ip, TcpTarget(echo).port).close()


def test_the_tablet_comes_back_somewhere_else():
    tunnel = open_tunnel(options.target_ip, TcpTarget(echo).port)
    tablet.disappear()
    tunnel.close()
    eventually("the phone notices", lambda: phone.says("tablet=absent", "airdrop=connecting"))
    time.sleep(5)
    picture("lost")
    tablet.appear()
    seconds = eventually("spare connections to the new place", lambda: tablet.count() == 24)
    print(f"       everything was back {seconds:.1f} s after the tablet appeared somewhere else")
    open_tunnel(options.target_ip, TcpTarget(echo).port).close()
    eventually("the tablet is there", lambda: phone.says("tablet=connected", "airdrop=open"))


def test_a_tablet_that_hangs_up_is_left_alone():
    tablet.knows_the_phone = False
    tablet.disappear()
    time.sleep(1)  # A connection to the old place may still be saying hello.
    hellos = tablet.hellos
    tablet.appear()
    eventually("the phone tells its user", lambda: phone.says("tablet=absent", "airdrop=refused"))
    time.sleep(10)
    assert tablet.hellos == hellos + 3, f"{tablet.hellos - hellos} new connections"
    picture("refused")
    tablet.knows_the_phone = True
    seconds = eventually("the phone tries again", lambda: tablet.count() == 24, seconds=60)
    print(f"       everything was back {seconds:.0f} s after the tablet knew the phone again")


SLOW = [test_idle_udp_stream_is_closed, test_connect_timeout]
GUESSING = [test_codes_cannot_be_guessed]
NO_CELLULAR = [test_without_cellular_nothing_gets_out]
CABLE = [test_cable_connections_do_not_depend_on_the_address]
AIRDROP_BEFORE = [test_only_the_paired_tablet_is_ours, test_there_are_always_spares, test_the_tablet_needs_no_code,
                  test_the_phone_answers_when_asked]
AIRDROP_AFTER = [test_without_a_name_the_address_is_enough, test_a_suspended_phone_starts_over,
                 test_the_tablet_comes_back_somewhere_else, test_a_tablet_that_hangs_up_is_left_alone]
# TLS cannot carry the end of only one direction, therefore the tablet asks for frames there. And it needs no password.
NOT_FOR_AIRDROP = [test_pipelined_handshake_with_data_and_fin, test_client_finishes_first, test_target_finishes_first,
                   test_nothing_is_lost_when_one_side_finishes_early, test_bulk_in_both_directions,
                   test_slow_reader_slows_the_sender, test_method_without_password_is_refused]


def own_address():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
        probe.connect(("192.0.2.1", 9))
        return probe.getsockname()[0]


def link_local_address():
    """The link of AirDrop has no other kind. The phone cannot use such an address without its interface."""
    for index, name in socket.if_nameindex():
        if name.startswith("en"):
            with socket.socket(socket.AF_INET6, socket.SOCK_DGRAM) as probe:
                try:
                    probe.connect(("fe80::1", 9, 0, index))
                    return probe.getsockname()[0], 0, 0, index
                except OSError:
                    pass  # not connected
    raise OSError("this machine has no link-local address")


def host_and_port(text):
    host, _, port = text.rpartition(":")
    return host, int(port)


def main():
    global options, tablet, phone
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server", type=host_and_port, default=("127.0.0.1", 7890), metavar="HOST:PORT")
    parser.add_argument("--code", required=True)
    parser.add_argument("--target-ip", help="address for the test targets (default: this machine's main address)")
    parser.add_argument("--slow", action="store_true", help="also run the tests that wait for timeouts")
    parser.add_argument("--no-cellular", action="store_true",
                        help="the server runs with --egress cellular on a machine without cellular")
    parser.add_argument("--cable", action="store_true",
                        help="only change the address: the server runs with --tethering --link bridge100. Uses sudo ifconfig")
    parser.add_argument("--guessing", action="store_true",
                        help="only try many codes: the server answers nobody new for ten minutes after that")
    parser.add_argument("--phone", metavar="COMMAND",
                        help="be the tablet on the link of AirDrop, and start the server with this. {tablet} is the text of the QR code")
    parser.add_argument("--picture", metavar="COMMAND", help="with --phone: how to keep a picture of the screen with the name {}")
    options = parser.parse_args()
    options.target_ip = options.target_ip or own_address()

    if options.no_cellular:
        tests = NO_CELLULAR
    elif options.guessing:
        tests = GUESSING
    elif options.cable:
        tests = CABLE
    else:
        others = NO_CELLULAR + GUESSING + CABLE + AIRDROP_BEFORE + AIRDROP_AFTER
        tests = [test for name, test in globals().items()
                 if name.startswith("test_") and test not in others and (options.slow or test not in SLOW)]
    if options.phone:
        tests = AIRDROP_BEFORE + [test for test in tests if test not in NOT_FOR_AIRDROP] + AIRDROP_AFTER
        tablet = Tablet()
        phone = Phone(options.phone, tablet)
        time.sleep(10 if options.picture else 4)  # The system may need some seconds to show its window.
    failures = 0
    for test in tests:
        try:
            test()
            print(f"ok     {test.__name__}", flush=True)
        except Exception:
            failures += 1
            print(f"FAILED {test.__name__}\n{traceback.format_exc()}", flush=True)
    if options.phone:
        phone.stop()
        tablet.disappear()
    print(f"{len(tests) - failures} of {len(tests)} passed")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
