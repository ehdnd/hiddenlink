#!/usr/bin/env python3
"""히든링크 아이폰 서버.

태블릿의 숨김 Wi-Fi로 들어온 연결을 이 아이폰의 셀룰러로만 내보내는 SOCKS5 서버다.
무료 앱 a-Shell mini(또는 a-Shell, Pythonista)에서 이 파일 하나로 돈다. Python 3.8 이상.

    python3 hiddenlink.py [--port 7890] [--code 123456] [--egress auto|none|IFNAME]
                          [--listen auto|IP] [--verbose]
"""

import argparse
import asyncio
import contextlib
import errno
import hmac
import ipaddress
import itertools
import json
import os
import re
import secrets
import shutil
import socket
import struct
import sys
import threading
import time
import unicodedata

try:
    import fcntl
except ImportError:
    fcntl = None

DARWIN = sys.platform in ("darwin", "ios")
IPHONE = DARWIN and (sys.platform == "ios" or os.uname().machine.startswith(("iPhone", "iPad", "iPod")))
WIFI = "en0"
CELLULAR = ["pdp_ip%d" % number for number in range(10)]

if DARWIN:
    SIOCGIFADDR, SIOCGIFNETMASK = 0xC0206921, 0xC0206925
    KEEPALIVE_IDLE, KEEPALIVE_INTERVAL, KEEPALIVE_COUNT, NOTSENT_LOWAT = 0x10, 0x101, 0x102, 0x201
else:
    SIOCGIFADDR, SIOCGIFNETMASK = 0x8915, 0x891B
    KEEPALIVE_IDLE, KEEPALIVE_INTERVAL, KEEPALIVE_COUNT, NOTSENT_LOWAT = 4, 5, 6, 25
IP_BOUND_IF, IPV6_BOUND_IF = 25, 125  # Darwin
FAMILY = {4: socket.AF_INET, 6: socket.AF_INET6}

USER = b"tab"
UOT_HOST = b"sp.v2.udp-over-tcp.arpa"

# SOCKS5 replies (RFC 1928)
OK, FAILED, NOT_ALLOWED, NET_UNREACHABLE, HOST_UNREACHABLE, REFUSED, TIMED_OUT, BAD_COMMAND, BAD_ADDRESS = range(9)
REPLY_FOR = {
    errno.ENETUNREACH: NET_UNREACHABLE,
    errno.ENETDOWN: NET_UNREACHABLE,
    errno.EADDRNOTAVAIL: NET_UNREACHABLE,
    errno.ENODEV: NET_UNREACHABLE,
    errno.ENXIO: NET_UNREACHABLE,
    errno.EHOSTUNREACH: HOST_UNREACHABLE,
    errno.EHOSTDOWN: HOST_UNREACHABLE,
    errno.ECONNREFUSED: REFUSED,
    errno.ETIMEDOUT: TIMED_OUT,
}
OUT_OF_RESOURCES = (errno.EMFILE, errno.ENFILE, errno.ENOBUFS, errno.ENOMEM)

# Bytes of an address for each address type, 0 = a domain name. SOCKS5 and UoT frames number them differently.
SOCKS_TYPES = {1: 4, 3: 0, 4: 16}
UOT_TYPES = {0: 4, 2: 0, 1: 16}

DNS_SERVERS = [ipaddress.ip_address("1.1.1.1"), ipaddress.ip_address("8.8.8.8")]
DNS_SERVER_V6 = ipaddress.ip_address("2606:4700:4700::1111")
DNS_A, DNS_AAAA = 1, 28

CHUNK = 64 * 1024  # the most that is held in memory per direction of a connection
RECEIVE_BUFFER = 512 * 1024  # of a connection from the tablet
UNSENT_LIMIT = 128 * 1024  # of a connection to the internet
CACHE_SIZE = 1000
WRONG_CODES, WRONG_CODE_MEMORY = 10, 600  # so many different wrong codes in so many seconds
REFUSAL_SHOWN = 30
HANDSHAKE_TIMEOUT = 30
CONNECT_TIMEOUT = 10
DNS_TIMEOUT = 2
HALF_CLOSED_IDLE = 120
UDP_IDLE = 120
TICK = 2


class Rejected(Exception):
    """A request that is answered with this SOCKS5 reply code."""

    def __init__(self, code):
        super().__init__("reply %d" % code)
        self.code = code


# ---------------------------------------------------------------- sockets and interfaces


def interface_address(name):
    """IPv4 address and netmask of an interface, None while it has none. OSError when that cannot be read."""
    if fcntl is None:
        raise OSError(errno.ENOSYS, "no fcntl")
    request = struct.pack("256s", name.encode())
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        try:
            address = fcntl.ioctl(sock, SIOCGIFADDR, request)[20:24]
            netmask = fcntl.ioctl(sock, SIOCGIFNETMASK, request)[20:24]
        except OSError as error:
            if error.errno == errno.EADDRNOTAVAIL:
                return None
            raise
    return ipaddress.IPv4Interface("%s/%s" % (socket.inet_ntoa(address), socket.inet_ntoa(netmask)))


def interface_with(address):
    """Name of the interface that has this IPv4 address, None when there is none."""
    for _, name in socket.if_nameindex():
        try:
            found = interface_address(name)
        except OSError:
            continue
        if found and str(found.ip) == address:
            return name
    return None


def is_own_address(address):
    """False once no interface of this device has the address any more."""
    try:
        with socket.socket(FAMILY[ipaddress.ip_address(address).version], socket.SOCK_DGRAM) as sock:
            sock.bind((address, 0))
    except OSError as error:
        return error.errno != errno.EADDRNOTAVAIL
    return True


def open_socket(interface, version, kind):
    """Non-blocking socket tied to one interface, whatever the routing table prefers. None = not tied."""
    sock = socket.socket(FAMILY[version], kind)
    try:
        sock.setblocking(False)
        if interface is None:
            pass
        elif not DARWIN:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, interface.encode() + b"\0")
        elif version == 4:
            sock.setsockopt(socket.IPPROTO_IP, IP_BOUND_IF, socket.if_nametoindex(interface))
        else:
            sock.setsockopt(socket.IPPROTO_IPV6, IPV6_BOUND_IF, socket.if_nametoindex(interface))
    except BaseException:
        sock.close()
        raise
    return sock


def source_address(interface, destination):
    """Our own address towards a destination, None without a route. Connecting a UDP socket sends nothing."""
    try:
        if interface and destination.version == 4 and not DARWIN and interface_address(interface) is None:
            return None  # Linux would borrow the address of another interface
        with open_socket(interface, destination.version, socket.SOCK_DGRAM) as sock:
            sock.connect((str(destination), 53))
            return sock.getsockname()[0]
    except OSError as error:
        if error.errno in OUT_OF_RESOURCES:
            raise
        return None


def tune(sock):
    """No delay for small writes, and notice within two minutes that the tablet is gone."""
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
    sock.setsockopt(socket.IPPROTO_TCP, KEEPALIVE_IDLE, 60)
    sock.setsockopt(socket.IPPROTO_TCP, KEEPALIVE_INTERVAL, 15)
    sock.setsockopt(socket.IPPROTO_TCP, KEEPALIVE_COUNT, 4)


@contextlib.contextmanager
def closing(sock):
    """Close normally at the end, but with RST after a failure: a broken transfer must not look finished."""
    try:
        yield sock
    except BaseException:
        with contextlib.suppress(OSError):
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        raise
    finally:
        sock.close()


async def readable(sock):
    """Wait until a socket has something to read."""
    loop = asyncio.get_running_loop()
    ready = loop.create_future()
    loop.add_reader(sock, lambda: ready.done() or ready.set_result(None))
    try:
        await ready
    finally:
        loop.remove_reader(sock)


async def writable(sock):
    """Wait until a socket wants more data."""
    loop = asyncio.get_running_loop()
    ready = loop.create_future()
    loop.add_writer(sock, lambda: ready.done() or ready.set_result(None))
    try:
        await ready
    finally:
        loop.remove_writer(sock)


# ---------------------------------------------------------------- the way out


class Nat64:
    """IPv4 addresses written inside an IPv6 prefix of the carrier (RFC 6052)."""

    def __init__(self, network):
        self.network = network
        self.positions = [n for n in range(network.prefixlen // 8, 16) if n != 8][:4]

    def to_ipv6(self, address):
        raw = bytearray(self.network.network_address.packed)
        for position, byte in zip(self.positions, address.packed):
            raw[position] = byte
        return ipaddress.IPv6Address(bytes(raw))

    def to_ipv4(self, address):
        return ipaddress.IPv4Address(bytes(address.packed[n] for n in self.positions))

    @classmethod
    def learn(cls, written, address):
        """The prefix, from an IPv4 address and the IPv6 form that the carrier gave it."""
        for length in (96, 64, 56, 48, 40, 32):
            nat64 = cls(ipaddress.IPv6Network((written, length), strict=False))
            if nat64.to_ipv6(address) == written:
                return nat64
        return None


async def system_lookup(host):
    """IPv6 addresses from the phone's own resolver. A daemon thread, so that a stuck lookup cannot delay quitting."""
    loop = asyncio.get_running_loop()
    result = loop.create_future()

    def look_up():
        try:
            found = socket.getaddrinfo(host, None, 0, socket.SOCK_STREAM, 0, getattr(socket, "AI_DEFAULT", 0))
        except OSError:
            found = []
        with contextlib.suppress(RuntimeError):  # the server has quit in the meantime
            loop.call_soon_threadsafe(lambda: result.done() or result.set_result(found))

    try:
        threading.Thread(target=look_up, daemon=True).start()
        found = await asyncio.wait_for(result, 3)
    except (RuntimeError, asyncio.TimeoutError):  # no thread to be had, or no answer
        return []
    return [ipaddress.IPv6Address(item[4][0].partition("%")[0]) for item in found if item[0] == socket.AF_INET6]


class Egress:
    """The interface that everything leaves through, and what can be reached there."""

    def __init__(self, choice):
        if choice == "auto":
            self.candidates = list(CELLULAR) if IPHONE else [None]
        else:
            self.candidates = [None if choice == "none" else choice]
        self.interface = self.candidates[0]
        self.v4 = self.v6 = None  # our own addresses there, None without a route
        self.nat64 = None  # task that finds the carrier's Nat64
        self.silent = False  # True once nothing answers although there is a route
        self.refresh()

    @property
    def up(self):
        return bool(self.v4 or self.v6) and not self.silent

    def refresh(self):
        """Take the first candidate that has a route to the internet."""
        for interface in self.candidates:
            try:
                v4 = source_address(interface, DNS_SERVERS[0])
                v6 = source_address(interface, DNS_SERVER_V6)
            except OSError:  # out of file descriptors: nothing learned
                return
            if v4 or v6:
                break
        else:
            interface = self.interface
        if (interface, v4, v6) != (self.interface, self.v4, self.v6):
            self.interface, self.v4, self.v6, self.nat64 = interface, v4, v6, None

    async def settle(self):
        """Really ask somebody. A phone can have several cellular interfaces with a route (data, calls), and iOS can
        keep a single app off cellular. The first interface that gets an answer is preferred from now on."""
        for interface in self.candidates:
            for server in (*DNS_SERVERS, DNS_SERVER_V6):
                if source_address(interface, server) and await answers(interface, server):
                    self.candidates.remove(interface)
                    self.candidates.insert(0, interface)
                    self.silent = False
                    self.refresh()
                    return
        self.silent = True

    async def reachable(self, address):
        """The address as this carrier can reach it: IPv4 needs NAT64 on an IPv6-only network."""
        if address.version == 6 or self.v4 or not self.v6:
            return address
        if self.nat64 is None:
            self.nat64 = asyncio.get_running_loop().create_task(self._find_nat64(address))
        return (await asyncio.shield(self.nat64)).to_ipv6(address)

    async def _find_nat64(self, address):
        known = [ipaddress.ip_address("192.0.0.170"), ipaddress.ip_address("192.0.0.171")]  # RFC 7050
        for host, originals in ((str(address), [address]), ("ipv4only.arpa", known)):
            for found in await system_lookup(host):
                for original in originals:
                    nat64 = None if found.ipv4_mapped else Nat64.learn(found, original)
                    if nat64:
                        return nat64
        return Nat64(ipaddress.ip_network("64:ff9b::/96"))

    def original(self, address):
        """Undo reachable()."""
        if self.nat64 and self.nat64.done() and address in self.nat64.result().network:
            return self.nat64.result().to_ipv4(address)
        return address

    async def connect(self, kind, address, port):
        """A connected socket."""
        address = await self.reachable(address)
        sock = open_socket(self.interface, address.version, kind)
        try:
            await asyncio.get_running_loop().sock_connect(sock, (str(address), port))
        except BaseException:
            sock.close()
            raise
        return sock


# ---------------------------------------------------------------- DNS


def dns_query(name, record):
    labels = name.split(b".")
    if not all(0 < len(label) < 64 for label in labels):
        raise ValueError("bad name")
    question = b"".join(bytes([len(label)]) + label for label in labels) + b"\0" + struct.pack(">HH", record, 1)
    return secrets.token_bytes(2) + struct.pack(">HHHHH", 0x0100, 1, 0, 0, 0) + question


def dns_addresses(query, reply):
    """(addresses, seconds to live) from a reply, None when it was cut off. ValueError when it is no answer."""
    try:
        flags, _, count = struct.unpack_from(">HHH", reply, 2)
        if reply[:2] != query[:2] or not flags & 0x8000 or reply[12 : len(query)].lower() != query[12:].lower():
            raise ValueError("not the answer to this query")
        if flags & 0x000F not in (0, 3):
            raise ValueError("the server failed")
        if flags & 0x0200:
            return None
        addresses, lifetime, position = [], 600, len(query)
        for _ in range(count):
            while 0 < reply[position] < 0xC0:
                position += 1 + reply[position]
            position += 2 if reply[position] else 1
            record, _, ttl, size = struct.unpack_from(">HHIH", reply, position)
            position += 10
            if record in (DNS_A, DNS_AAAA):
                addresses.append(ipaddress.ip_address(reply[position : position + size]))
                lifetime = min(lifetime, ttl)
            position += size
    except (struct.error, IndexError):
        raise ValueError("damaged reply") from None
    return addresses, lifetime


async def dns_exchange(sock, query):
    """Send a query over a connected UDP or TCP socket and return the reply."""
    stream = Stream(sock)
    if sock.type == socket.SOCK_DGRAM:
        await stream.send(query)
        return await asyncio.get_running_loop().sock_recv(sock, 4096)
    await stream.send(struct.pack(">H", len(query)) + query)
    return await stream.read(struct.unpack(">H", await stream.read(2))[0])


async def answers(interface, server):
    """True when a DNS server replies through this interface."""
    query = dns_query(b"apple.com", DNS_A)
    try:
        with open_socket(interface, server.version, socket.SOCK_DGRAM) as sock:
            sock.connect((str(server), 53))
            dns_addresses(query, await asyncio.wait_for(dns_exchange(sock, query), DNS_TIMEOUT))
    except (OSError, ValueError, asyncio.TimeoutError):
        return False
    return True


class Resolver:
    """Small DNS client that asks public servers through the way out, never the resolver of the Wi-Fi."""

    def __init__(self, egress):
        self.egress = egress
        self.cache = {}

    async def lookup(self, name):
        """Addresses of a name: IPv4 if it has any, otherwise IPv6."""
        name = name.lower().rstrip(b".")
        expires, addresses = self.cache.get(name, (0, []))
        if time.monotonic() < expires:
            return addresses
        for record in (DNS_A, DNS_AAAA):
            addresses, lifetime = await self._ask(name, record)
            if addresses:
                if len(self.cache) >= CACHE_SIZE:
                    self.cache.clear()
                self.cache[name] = time.monotonic() + max(lifetime, 5), addresses
                return addresses
        raise Rejected(HOST_UNREACHABLE)

    async def _ask(self, name, record):
        try:
            query = dns_query(name, record)
        except ValueError:
            raise Rejected(HOST_UNREACHABLE) from None
        for server in DNS_SERVERS * 2:
            for kind in (socket.SOCK_DGRAM, socket.SOCK_STREAM):
                try:
                    found = await asyncio.wait_for(self._exchange(server, kind, query), DNS_TIMEOUT)
                except (OSError, EOFError, ValueError, asyncio.TimeoutError):
                    break
                if found:
                    return found
        raise Rejected(HOST_UNREACHABLE)

    async def _exchange(self, server, kind, query):
        with await self.egress.connect(kind, server, 53) as sock:
            return dns_addresses(query, await dns_exchange(sock, query))


# ---------------------------------------------------------------- SOCKS5


class Stream:
    """A socket and the bytes that were read from it but not used yet: clients may pipeline."""

    def __init__(self, sock):
        self.sock = sock
        self.unused = bytearray()

    async def read(self, size):
        while len(self.unused) < size:
            data = await asyncio.get_running_loop().sock_recv(self.sock, CHUNK)
            if not data:
                raise EOFError("closed by the other side")
            self.unused += data
        data = bytes(self.unused[:size])
        del self.unused[:size]
        return data

    async def read_address(self, types):
        """(host, port). The host is an ipaddress object, or bytes for a domain name."""
        size = types.get((await self.read(1))[0])
        if size is None:
            raise Rejected(BAD_ADDRESS)
        if size:
            host = ipaddress.ip_address(await self.read(size))
        else:
            host = await self.read((await self.read(1))[0])
        return host, struct.unpack(">H", await self.read(2))[0]

    async def send(self, data):
        await asyncio.get_running_loop().sock_sendall(self.sock, data)


def reply(code):
    return struct.pack(">BBBBIH", 5, code, 0, 1, 0, 0)


def reply_code(error):
    if isinstance(error, Rejected):
        return error.code
    if isinstance(error, asyncio.TimeoutError):
        return TIMED_OUT
    return REPLY_FOR.get(error.errno, FAILED)


class Link:
    """One connection from the tablet."""

    def __init__(self, address):
        self.own_addresses = {address}
        self.moved = 0  # bytes in both directions


class Server:
    """SOCKS5 for devices on the Wi-Fi: CONNECT and UDP over TCP, always out through the egress."""

    def __init__(self, port, code, egress, listen="auto", log=lambda text: None):
        self.port = port
        self.code = code.encode()
        self.egress = egress
        self.resolver = Resolver(egress)
        self.listen = listen
        self.log = log
        self.wifi_name = WIFI if listen == "auto" else interface_with(listen)
        self.wifi = None  # our address on the Wi-Fi with its subnet
        self.wifi_known = False  # False = this system does not tell
        self.links = {}  # task -> Link
        self.received = self.sent = 0  # bytes from and to the internet
        self.timeouts = 0  # connects in a row that got no answer
        self.settling = None  # task that looks for a way out that works
        self.guests = set()  # devices whose last code was right
        self.wrong = {}  # wrong code -> when it was tried first
        self.refused = None  # when a code was last not looked at because of them
        self.listener = None
        self.accepting = None
        self._look_around()

    def start(self):
        """OSError when the port is taken."""
        self.listener = self._open_listener()
        self.accepting = asyncio.get_running_loop().create_task(self._accept())
        self._settle()

    def restart(self):
        """iOS takes the listening socket away from a suspended app without telling it."""
        self.accepting.cancel()
        self.accepting = asyncio.get_running_loop().create_task(self._accept())

    def _look_around(self):
        try:
            if self.wifi_name is None:
                raise OSError(errno.ENODEV, "no such interface")
            self.wifi, self.wifi_known = interface_address(self.wifi_name), True
        except OSError as error:
            if error.errno not in OUT_OF_RESOURCES:
                self.wifi, self.wifi_known = None, False

    def _settle(self):
        if self.settling is None or self.settling.done():
            self.settling = asyncio.get_running_loop().create_task(self.egress.settle())

    def refresh(self):
        """Look at both sides again, and drop connections whose own address is gone: they can never recover."""
        self._look_around()
        self.egress.refresh()
        if self.egress.silent:
            self._settle()
        used = set().union(*(link.own_addresses for link in self.links.values()))
        gone = {address for address in used if not is_own_address(address)}
        for task, link in list(self.links.items()):
            if link.own_addresses & gone:
                task.cancel()

    # -- accepting

    def _open_listener(self):
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            listener.setblocking(False)
            # A weak uplink has to slow the tablet down. In large buffers an upload seems done long before it is,
            # and apps lose their patience with the answer.
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, RECEIVE_BUFFER)
            listener.bind(("" if self.listen == "auto" else self.listen, self.port))
            listener.listen(512)
        except BaseException:
            listener.close()
            raise
        return listener

    async def _accept(self):
        # loop.sock_accept() is not used: on Python 3.8 it leaves the listener registered when it is cancelled
        try:
            while True:
                try:
                    if self.listener is None:
                        self.listener = self._open_listener()
                    await readable(self.listener)
                    with contextlib.suppress(BlockingIOError):
                        while True:
                            self._admit(self.listener.accept()[0])
                except OSError as error:
                    self.log("accept: %s" % error)
                    if error.errno not in OUT_OF_RESOURCES:
                        self._close_listener()
                    await asyncio.sleep(0.1)
        finally:
            self._close_listener()

    def _close_listener(self):
        if self.listener:
            self.listener.close()
            self.listener = None

    def _admit(self, sock):
        try:
            sock.setblocking(False)
            local, peer = sock.getsockname()[0], sock.getpeername()[0]
        except OSError:  # gone again already
            sock.close()
            return
        if not self._from_wifi(local, peer):
            self._look_around()  # the address may just have changed
        if not self._from_wifi(local, peer):
            self.log("%s: not on the Wi-Fi" % peer)
            sock.close()
            return
        task = asyncio.get_running_loop().create_task(self._serve(sock))
        self.links[task] = Link(local)
        task.add_done_callback(self.links.pop)

    def _from_wifi(self, local, peer):
        """Only neighbours on the Wi-Fi may use this server, never anyone on the cellular side."""
        peer = ipaddress.ip_address(peer)
        if self.wifi_known:
            return self.wifi is not None and local == str(self.wifi.ip) and peer in self.wifi.network
        return peer.is_private and (self.egress.interface is None or local != self.egress.v4)

    # -- one connection

    async def _serve(self, sock):
        try:
            with closing(sock):
                tune(sock)
                stream = Stream(sock)
                request = await asyncio.wait_for(self._handshake(stream), HANDSHAKE_TIMEOUT)
                if request:
                    await self._fulfil(stream, *request)
        except (OSError, EOFError, Rejected, asyncio.TimeoutError) as error:
            self.log("connection ended: %s" % (str(error) or "timed out"))

    async def _handshake(self, stream):
        """Greeting, login, request. Returns (host, port), or None when the client was turned away."""
        version, count = await stream.read(2)
        if version != 5:
            return None
        if 2 not in await stream.read(count):
            await stream.send(b"\x05\xff")
            return None
        await stream.send(b"\x05\x02")
        _, size = await stream.read(2)
        user = await stream.read(size)
        password = await stream.read((await stream.read(1))[0])
        right = self._judge(stream.sock.getpeername()[0], password if user == USER else b"")
        if right is None:
            return None
        if not right:
            self.log("wrong code")
            await stream.send(b"\x01\x01")
            await asyncio.sleep(1)
            return None
        await stream.send(b"\x01\x00")
        _, command, _ = await stream.read(3)
        try:
            if command != 1:
                raise Rejected(BAD_COMMAND)
            return await stream.read_address(SOCKS_TYPES)
        except Rejected as error:
            await stream.send(reply(error.code))
            return None

    def _judge(self, peer, code):
        """Whether the code is right. None when others have been wrong too often: then it is not even looked at.

        A tablet that repeats an outdated code counts once, and a device that knew the code is never locked out.
        Others hear nothing even about a code known to be wrong, or the tablet would ask its user for the right one.
        """
        now = time.monotonic()
        self.wrong = {code: since for code, since in self.wrong.items() if now - since < WRONG_CODE_MEMORY}
        if peer not in self.guests and len(self.wrong) >= WRONG_CODES:
            self.refused = now
            return None
        if hmac.compare_digest(code, self.code):
            self.guests.add(peer)
            return True
        self.guests.discard(peer)
        self.wrong.setdefault(code, now)
        return False

    async def _fulfil(self, stream, host, port):
        if isinstance(host, bytes) and host.lower() == UOT_HOST:
            await stream.send(reply(OK))
            remote = await asyncio.wait_for(self._udp_request(stream), UDP_IDLE)
            await UdpSession(self, stream, remote).run()
            return
        name = "%s:%d" % (host.decode("ascii", "replace") if isinstance(host, bytes) else host, port)
        try:
            upstream = await self._dial(host, port)
        except (OSError, Rejected, asyncio.TimeoutError) as error:
            self.log("%s: %s" % (name, str(error) or "timed out"))
            await stream.send(reply(reply_code(error)))
            return
        self.log(name)
        with closing(upstream):
            upstream.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            upstream.setsockopt(socket.IPPROTO_TCP, NOTSENT_LOWAT, UNSENT_LIMIT)
            link = self.links[asyncio.current_task()]
            link.own_addresses.add(upstream.getsockname()[0])
            await stream.send(reply(OK))
            await self._relay(link, stream, upstream)

    async def _udp_request(self, stream):
        """The fixed peer of a UDP over TCP stream, None when every datagram names its own."""
        fixed = await stream.read(1) != b"\0"
        remote = await stream.read_address(SOCKS_TYPES)
        return remote if fixed else None

    async def resolve(self, host):
        """Addresses of a destination that may be reached: not this phone, not its neighbours on the Wi-Fi."""
        try:
            found = [ipaddress.ip_address(host.decode("ascii")) if isinstance(host, bytes) else host]
        except ValueError:
            found = await self.resolver.lookup(host)
        found = [getattr(address, "ipv4_mapped", None) or address for address in found]
        allowed = [address for address in found if not self._forbidden(address)]
        if not allowed:
            raise Rejected(NOT_ALLOWED)
        return allowed

    def _forbidden(self, address):
        return (
            address.is_loopback
            or address.is_link_local
            or address.is_multicast
            or address.is_unspecified
            or (self.wifi is not None and address in self.wifi.network)
            or str(address) in (self.egress.v4, self.egress.v6)
        )

    async def _dial(self, host, port):
        addresses = (await self.resolve(host))[:3]
        for address in addresses:
            attempt = self.egress.connect(socket.SOCK_STREAM, address, port)
            try:
                upstream = await asyncio.wait_for(attempt, CONNECT_TIMEOUT / len(addresses))
            except (OSError, asyncio.TimeoutError) as error:
                failure = error
                self._check_egress(reply_code(error))
            else:
                self.timeouts, self.egress.silent = 0, False
                return upstream
        raise failure

    def _check_egress(self, code):
        """Connections start failing: look at the way out again."""
        if code in (NET_UNREACHABLE, HOST_UNREACHABLE):
            self.egress.refresh()
        elif code == TIMED_OUT:
            self.timeouts += 1
            if self.timeouts >= 3:
                self.timeouts = 0
                self._settle()

    async def _relay(self, link, stream, upstream):
        """Copy both ways. When one side is done sending, the other may still go on."""
        loop = asyncio.get_running_loop()
        if stream.unused:
            await loop.sock_sendall(upstream, stream.unused)
            self.sent += len(stream.unused)
        tasks = {
            loop.create_task(self._copy(link, stream.sock, upstream, "sent")),
            loop.create_task(self._copy(link, upstream, stream.sock, "received")),
        }
        running, patience = tasks, None
        try:
            while running:
                moved = link.moved
                done, running = await asyncio.wait(running, timeout=patience, return_when=asyncio.FIRST_COMPLETED)
                for task in done:
                    task.result()
                if not done and link.moved == moved:
                    raise asyncio.TimeoutError
                patience = HALF_CLOSED_IDLE
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)

    async def _copy(self, link, source, target, counter):
        loop = asyncio.get_running_loop()
        for turn in itertools.count(1):
            data = await loop.sock_recv(source, CHUNK)
            if not data:
                target.shutdown(socket.SHUT_WR)
                return
            if counter == "sent":
                await writable(target)  # Darwin applies NOTSENT_LOWAT only to those who ask
            await loop.sock_sendall(target, data)
            link.moved += len(data)
            setattr(self, counter, getattr(self, counter) + len(data))
            if turn % 16 == 0:
                await asyncio.sleep(0)  # a fast transfer never has to wait: let the others have their turn


class UdpSession:
    """UDP over TCP as sing-box does it (UoT v2): one stream carries the datagrams of one UDP socket."""

    def __init__(self, server, stream, remote):
        self.server = server
        self.stream = stream
        self.remote = remote  # (host, port) when the stream has one fixed peer
        self.peer = None  # its address and port
        self.sockets = {}  # by interface and IP version
        self.targets = {}  # (host, port) as the client writes it -> (socket, address)
        self.headers = {}  # address of a sender -> what goes in front of its datagrams, None = drop them
        self.tasks = []
        self.over = asyncio.get_running_loop().create_future()
        self.sending = asyncio.Lock()
        self.last_used = time.monotonic()

    async def run(self):
        """Until the client leaves, a socket breaks or nothing has happened for a while."""
        self._start(self._from_client())
        try:
            while not self.over.done():
                left = self.last_used + UDP_IDLE - time.monotonic()
                if left <= 0:
                    return
                await asyncio.wait({self.over}, timeout=left)
        finally:
            for task in self.tasks:
                task.cancel()
            await asyncio.gather(*self.tasks, return_exceptions=True)
            for sock in self.sockets.values():
                sock.close()

    def _start(self, work):
        task = asyncio.get_running_loop().create_task(work)
        task.add_done_callback(lambda _: self.over.done() or self.over.set_result(None))
        self.tasks.append(task)

    async def _from_client(self):
        for turn in itertools.count(1):
            target = self.remote or await self.stream.read_address(UOT_TYPES)
            size = struct.unpack(">H", await self.stream.read(2))[0]
            data = await self.stream.read(size)
            self.last_used = time.monotonic()
            try:
                if target not in self.targets:
                    found = await self._find(*target)
                    if len(self.targets) >= CACHE_SIZE:
                        self.targets.clear()
                    self.targets[target] = found
                sock, address = self.targets[target]
                sock.sendto(data, address)
                self.server.sent += size
            except (OSError, Rejected):  # a lost datagram; the next one looks for the way again
                self.targets.pop(target, None)
            if turn % 32 == 0:
                await asyncio.sleep(0)

    async def _find(self, host, port):
        egress = self.server.egress
        address = await egress.reachable((await self.server.resolve(host))[0])
        self.peer = address, port
        key = egress.interface, address.version
        if key not in self.sockets:
            self.sockets[key] = open_socket(egress.interface, address.version, socket.SOCK_DGRAM)
            self._start(self._to_client(self.sockets[key]))
        return self.sockets[key], (str(address), port)

    async def _to_client(self, sock):
        while True:
            await readable(sock)
            frames = bytearray()
            while len(frames) < CHUNK:
                try:
                    data, source = sock.recvfrom(65535)
                except BlockingIOError:
                    break
                if source not in self.headers:
                    if len(self.headers) >= CACHE_SIZE:
                        self.headers.clear()
                    self.headers[source] = self._header(source)
                if self.headers[source] is not None:
                    frames += self.headers[source] + struct.pack(">H", len(data)) + data
                    self.server.received += len(data)
            if frames:
                self.last_used = time.monotonic()
                async with self.sending:
                    await self.stream.send(frames)

    def _header(self, source):
        address, port = ipaddress.ip_address(source[0].partition("%")[0]), source[1]
        if self.remote:
            return b"" if (address, port) == self.peer else None
        address = self.server.egress.original(address)
        return bytes([0 if address.version == 4 else 1]) + address.packed + struct.pack(">H", port)


# ---------------------------------------------------------------- the screen


def width(text):
    return sum(2 if unicodedata.east_asian_width(letter) in "WF" else 1 for letter in text)


class Screen:
    """Plain lines, and one status line that is rewritten in place. Output problems never stop the server."""

    def __init__(self):
        self.used = 0  # columns of the status line that is on the screen
        with contextlib.suppress(AttributeError, OSError, ValueError):
            sys.stdout.reconfigure(errors="replace")

    def line(self, *lines):
        clear = "\r" + " " * self.used + "\r" if self.used else ""
        self.used = 0
        self._write(clear + "\n".join(lines) + "\n")

    def status(self, text):
        # One column stays free, because a wrapped line cannot be rewritten. Some terminals give 0 as their size.
        limit = (shutil.get_terminal_size((40, 24)).columns or 40) - 1
        while width(text) > limit:
            text = text[:-1]
        self._write("\r" + text + " " * (self.used - width(text)))
        self.used = width(text)

    def _write(self, text):
        with contextlib.suppress(OSError, ValueError):
            sys.stdout.write(text)
            sys.stdout.flush()


def describe_wifi(server):
    if not server.wifi_known:
        return ["Wi-Fi 주소  알 수 없음", "  설정 > Wi-Fi > (i)에서 볼 수 있습니다."]
    if server.wifi is None:
        return [
            "Wi-Fi 주소  연결 안 됨",
            "  설정 > Wi-Fi > 기타에서 태블릿의",
            "  숨김 네트워크에 연결해 주세요.",
        ]
    if server.wifi.ip.is_link_local:
        return [
            "Wi-Fi 주소  자동으로 받지 못함",
            "  태블릿 앱에서 'Wi-Fi에는 연결됐는데",
            "  찾지 못하나요?'를 누르고, 나온 값을",
            "  설정 > Wi-Fi > (i) > IP 구성 > 수동에",
            "  넣어 주세요.",
        ]
    return ["Wi-Fi 주소  %s" % server.wifi.ip]


def describe_egress(egress):
    if egress.interface is None:
        return ["인터넷      %s (셀룰러 고정 안 함)" % ("연결됨" if egress.up else "연결 안 됨")]
    if egress.up:
        return ["셀룰러      연결됨 (%s)" % egress.interface]
    return [
        "셀룰러      연결 안 됨",
        "  설정 > 셀룰러에서 셀룰러 데이터와",
        "  이 앱의 셀룰러 사용을 켜 주세요.",
    ]


def describe_guard(server):
    if server.refused is None or time.monotonic() - server.refused > REFUSAL_SHOWN:
        return []
    return [
        "틀린 코드가 너무 많이 들어왔습니다",
        "  Ctrl-C로 끄고 다시 실행한 뒤",
        "  태블릿에 연결 코드를 다시 넣어 주세요.",
    ]


# ---------------------------------------------------------------- start


def saved_code(path):
    try:
        with open(path, encoding="utf-8") as file:
            code = json.load(file)["code"]
        return code if re.fullmatch("[0-9]{6}", code) else None
    except (OSError, ValueError, KeyError, TypeError):
        return None


def save_code(path, code):
    try:
        with open(path + ".new", "w", encoding="utf-8") as file:
            json.dump({"code": code}, file)
        os.replace(path + ".new", path)
        return True
    except OSError:
        return False


def pairing_code(chosen, paths):
    """The code from the command line, else the saved one, else a new one. Kept for the next start."""
    saved = next(filter(None, map(saved_code, paths)), None)
    code = chosen or saved or "%06d" % secrets.randbelow(10**6)
    if code != saved:
        any(save_code(path, code) for path in paths)
    return code


def allow_many_files():
    """iOS starts with 256 open files, a busy tablet needs more: every connection takes two."""
    with contextlib.suppress(ImportError, OSError, ValueError):
        import resource

        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        wanted = 4096 if hard == resource.RLIM_INFINITY else min(4096, hard)
        if soft != resource.RLIM_INFINITY and soft < wanted:
            resource.setrlimit(resource.RLIMIT_NOFILE, (wanted, hard))


def parse_arguments(arguments):
    def code(text):
        if not re.fullmatch("[0-9]{6}", text):
            raise argparse.ArgumentTypeError("숫자 6자리여야 합니다")
        return text

    def port(text):
        if not text.isdigit() or not 0 < int(text) < 65536:
            raise argparse.ArgumentTypeError("1부터 65535까지의 숫자여야 합니다")
        return int(text)

    def listen(text):
        if text != "auto":
            try:
                ipaddress.IPv4Address(text)
            except ValueError:
                raise argparse.ArgumentTypeError("auto 또는 IPv4 주소여야 합니다") from None
        return text

    parser = argparse.ArgumentParser(description="태블릿이 이 아이폰의 셀룰러 인터넷을 쓰게 하는 서버")
    parser.add_argument("--port", type=port, default=7890, help="받을 포트 (기본 7890)")
    parser.add_argument("--code", type=code, help="연결 코드 6자리 (기본: 저장된 코드)")
    parser.add_argument("--egress", default="auto", help="auto, none 또는 나갈 인터페이스 이름")
    parser.add_argument("--listen", type=listen, default="auto", help="auto 또는 받을 IP 주소")
    parser.add_argument("--verbose", action="store_true", help="연결을 하나씩 보여 줌")
    return parser.parse_args(arguments)


async def serve(options, screen):
    folders = os.path.expanduser("~/Documents"), os.path.dirname(os.path.abspath(__file__))
    code = pairing_code(options.code, [os.path.join(folder, ".hiddenlink.json") for folder in folders])
    egress = Egress(options.egress)
    log = screen.line if options.verbose else lambda text: None
    asyncio.get_running_loop().set_exception_handler(
        lambda _, context: log("error: %r" % context.get("exception", context["message"]))
    )
    server = Server(options.port, code, egress, options.listen, log)
    try:
        server.start()
    except OSError as error:
        screen.line(
            "서버를 시작하지 못했습니다: %s" % error.strerror,
            "포트 %d번을 이미 쓰고 있다면 앱을" % options.port,
            "완전히 닫았다가 다시 열어 주세요.",
        )
        return 1

    shown = describe_wifi(server), describe_egress(egress), []
    screen.line("", "히든링크 아이폰 서버", "-" * 36, *shown[0], *shown[1])
    screen.line("포트        %d" % options.port, "연결 코드   %s" % code, "-" * 36)
    screen.line("태블릿 앱에 연결 코드를 넣어 주세요.", "쓰는 동안 이 화면을 켜 두세요.")
    screen.line("끝내려면 Ctrl-C를 누르세요.", "")

    clock, wall_clock, received, sent = time.monotonic(), time.time(), 0, 0
    while True:
        await asyncio.sleep(TICK)
        if time.time() - wall_clock > 5 * TICK:
            server.restart()
        wall_clock = time.time()
        server.refresh()
        now = describe_wifi(server), describe_egress(egress), describe_guard(server)
        for before, after in zip(shown, now):
            if after and after != before:
                screen.line(*after)
        shown = now
        seconds, clock = time.monotonic() - clock, time.monotonic()
        megabits = [(new - old) * 8 / 1e6 / seconds for new, old in ((server.received, received), (server.sent, sent))]
        received, sent = server.received, server.sent
        screen.status("연결 %d | 받기 %.1f | 보내기 %.1f Mbps" % (len(server.links), *megabits))


def main():
    options = parse_arguments(None)
    screen = Screen()
    allow_many_files()
    try:
        return asyncio.run(serve(options, screen))
    except KeyboardInterrupt:
        screen.line("히든링크 서버를 껐습니다.")
        return 0


if __name__ == "__main__":
    sys.exit(main())
