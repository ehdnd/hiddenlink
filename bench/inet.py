"""The internet of the bench: DNS, HTTP, TCP and UDP test servers. Runs in the namespace net."""

import contextlib
import hashlib
import http.server
import json
import random
import socket
import socketserver
import struct
import threading
import time

WEB, SECOND = "203.0.113.10", "203.0.113.11"
ZONE = {
    "example.test": [WEB],
    "second.example.test": [SECOND],
    "connectivitycheck.gstatic.com": [WEB],
    "ipv4only.arpa": ["192.0.0.170", "192.0.0.171"],
    "big.example.test": ["203.0.113.%d" % n for n in range(1, 101)],  # too long for a UDP reply
}
NAT64 = "2001:db8:6464::"  # see ipv6_only_carrier in topo.sh
ECHO, COUNT, BURST, HOLD = 7, 9000, 9001, 9002  # TCP ports of the classes with these names
UDP_ECHO = [(WEB, 9999), (WEB, 9998), (SECOND, 9999)]

MEGABYTE = 1 << 20
PATTERN = random.Random(1).randbytes(MEGABYTE)
peers = set()  # every address that has ever talked to this internet


def blocks(megabytes):
    """Test data in which every block is different."""
    for number in range(megabytes):
        yield number.to_bytes(8, "big") + PATTERN[8:]


def digest(megabytes):
    total = hashlib.sha256()
    for block in blocks(megabytes):
        total.update(block)
    return total.hexdigest()


def seen(address):
    peers.add(address[0])


class Web(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        seen(self.client_address)
        if self.path.startswith("/bulk/"):
            megabytes = int(self.path.split("/")[2])
            self.reply_head(megabytes * MEGABYTE)
            for block in blocks(megabytes):
                self.connection.sendall(block)
        elif self.path == "/peers":
            self.reply(json.dumps(sorted(peers)).encode())
        else:
            self.reply(b"hello " + self.client_address[0].encode())

    def do_POST(self):
        seen(self.client_address)
        total, left = hashlib.sha256(), int(self.headers["Content-Length"])
        while left:
            data = self.rfile.read1(min(left, MEGABYTE))
            if not data:
                return
            total.update(data)
            left -= len(data)
        self.reply(total.hexdigest().encode())

    def reply_head(self, size):
        self.send_response(200)
        self.send_header("Content-Length", str(size))
        self.end_headers()

    def reply(self, body):
        self.reply_head(len(body))
        self.wfile.write(body)

    def log_message(self, *_):
        pass


class Echo(socketserver.BaseRequestHandler):
    def handle(self):
        seen(self.client_address)
        while data := self.request.recv(65536):
            self.request.sendall(data)


class Count(socketserver.BaseRequestHandler):
    """Speaks only after the client has shut down its side."""

    def handle(self):
        seen(self.client_address)
        size = 0
        while data := self.request.recv(65536):
            size += len(data)
        time.sleep(0.5)
        self.request.sendall(b"%d bytes" % size)


class Burst(socketserver.BaseRequestHandler):
    """Sends a megabyte and closes at once."""

    def handle(self):
        seen(self.client_address)
        self.request.sendall(PATTERN)


class Hold(socketserver.BaseRequestHandler):
    """Never answers."""

    def handle(self):
        seen(self.client_address)
        threading.Event().wait()


class DnsOverTcp(socketserver.StreamRequestHandler):
    def handle(self):
        seen(self.client_address)
        while head := self.rfile.read(2):
            query = self.rfile.read(struct.unpack(">H", head)[0])
            reply = dns_reply(query)
            self.wfile.write(struct.pack(">H", len(reply)) + reply)


def dns_reply(query, limit=65535, nat64=None):
    end, labels = 12, []
    while query[end]:
        labels.append(query[end + 1 : end + 1 + query[end]].decode())
        end += 1 + query[end]
    question = query[12 : end + 5]
    wanted = struct.unpack(">H", query[end + 1 : end + 3])[0]
    addresses = ZONE.get(".".join(labels).lower(), [])
    flags = 0x8180 if addresses else 0x8183
    if wanted == 1:
        records = [socket.inet_aton(address) for address in addresses]
    elif wanted == 28 and nat64:
        records = [socket.inet_pton(socket.AF_INET6, nat64 + address) for address in addresses]
    else:
        records = []
    answer = b"".join(b"\xc0\x0c" + struct.pack(">HHIH", wanted, 1, 30, len(data)) + data for data in records)
    if len(query) + len(answer) > limit:
        flags, records, answer = flags | 0x0200, [], b""
    return query[:2] + struct.pack(">HHHHH", flags, 1, len(records), 0, 0) + question + answer


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = daemon_threads = True
    request_queue_size = 1024


def answer_datagrams(sock, answer):
    while True:
        data, client = sock.recvfrom(65535)
        seen(client)
        with contextlib.suppress(OSError):  # no way back to this client
            sock.sendto(answer(data, client), client)


def echo_with_source(data, client):
    return ("%s:%d|" % client[:2]).encode() + data


def serve(family, resolvers, prefix=""):
    handlers = {80: Web, ECHO: Echo, COUNT: Count, BURST: Burst, HOLD: Hold}
    tcp = [((prefix + WEB, port), handler) for port, handler in handlers.items()]
    tcp += [((resolver, 53), DnsOverTcp) for resolver in resolvers]
    server_class = type("FamilyServer", (Server,), {"address_family": family})
    for address, handler in tcp:
        threading.Thread(target=server_class(address, handler).serve_forever, daemon=True).start()

    udp = [((prefix + address, port), echo_with_source) for address, port in UDP_ECHO]
    udp += [((resolver, 53), lambda query, _: dns_reply(query, 512, prefix)) for resolver in resolvers]
    for address, answer in udp:
        sock = socket.socket(family, socket.SOCK_DGRAM)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 * MEGABYTE)
        sock.bind(address)
        threading.Thread(target=answer_datagrams, args=(sock, answer), daemon=True).start()


def main():
    public = ["1.1.1.1", "8.8.8.8"]
    serve(socket.AF_INET, public)
    with open("/proc/net/dev") as devices:
        if "wan2:" in devices.read():
            carrier = ["2606:4700:4700::1111", "2001:db8:64::1", *(NAT64 + resolver for resolver in public)]
            serve(socket.AF_INET6, carrier, NAT64)
    print("ready", flush=True)
    threading.Event().wait()


if __name__ == "__main__":
    main()
