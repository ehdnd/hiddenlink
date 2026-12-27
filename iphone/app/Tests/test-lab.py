#!/usr/bin/env python3
"""Plays the tablet's experiment app: announces itself, lets the experiment page of the iPhone app come in, and gives it
orders.  usage: test-lab.py [sharing]   sharing: the page's window for sending the test file is open"""
import json, socket, subprocess, sys, time

def pattern(count): return bytes((i * 31 + (i >> 8)) & 255 for i in range(count))

class Phone:
    def __init__(self, server):
        self.link, _ = server.accept(); self.link.settimeout(20); self.hello = self.answer()
    def read(self, count):
        data = b''
        while len(data) < count:
            part = self.link.recv(count - len(data)); assert part, f'closed after {len(data)} of {count}'; data += part
        return data
    def answer(self):
        assert self.read(1) == b'J'; return json.loads(self.read(int.from_bytes(self.read(4), 'big')))
    def order(self, **order):
        text = json.dumps(order).encode(); self.link.sendall(b'J' + len(text).to_bytes(4, 'big') + text)
    def ask(self, **order): self.order(**order); return self.answer()

server = socket.create_server(('::', 7897), family=socket.AF_INET6, dualstack_ipv6=True); server.settimeout(20)
udp = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM); udp.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
udp.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 << 20); udp.bind(('::', 7898)); udp.settimeout(1)
def arrived():  # what has come: the order's number, which ones, and how large
    ids, numbers, sizes = set(), [], set()
    try:
        while True: data = udp.recv(4096); ids.add(int.from_bytes(data[:2], 'big')); numbers.append(int.from_bytes(data[2:6], 'big')); sizes.add(len(data))
    except TimeoutError: return ids, numbers, sizes

name = subprocess.Popen(['dns-sd', '-R', 'tab', '_hiddenlink-tab._tcp', 'local', '7897'])
try:
    phone = Phone(server); print(phone.hello); assert phone.hello['tag'] == '0' and phone.hello['app'] and phone.hello['os'] and phone.hello['wifi']
    for i in range(20): phone.link.sendall(bytes([69, i])); assert phone.read(1) == bytes([i])
    for size in (0, 1, 24 * 1024, 5_000_000):
        phone.link.sendall(b'D' + size.to_bytes(4, 'big')); assert phone.read(size) == pattern(size), f'download of {size}'
        phone.link.sendall(b'U' + size.to_bytes(4, 'big') + pattern(size)); assert phone.read(5) == b'K\xff\xff\xff\xff', f'upload of {size}'
    wrong = bytearray(pattern(5000)); wrong[4321] ^= 1
    phone.link.sendall(b'U' + (5000).to_bytes(4, 'big') + wrong + b'E\x07'); assert phone.read(6) == b'K' + (4321).to_bytes(4, 'big') + b'\x07'
    print('PASS the iPhone finds the tablet, enters, sends and receives')

    seen = phone.ask(do='look'); print(seen); assert any(one['name'] == 'lo0' and one['mtu'] > 1000 for one in seen['interfaces'])
    assert seen['sharing'] == ('sharing' in sys.argv), 'the iPhone must say whether its window for sending is open'
    number = 0
    for way in ('socket', 'connected'):
        for service in (0, 1, 2, 3, 4, 5, 6, 7, 8):
            number += 1; result = phone.ask(do='burst', id=number, count=100, size=1200, service=service, port=7898, way=way)
            ids, numbers, sizes = arrived(); print(way, service, result, len(numbers))
            assert result['sent'] == 100 and 'error' not in result, result
            assert ids == {number} and sizes == {1200} and len(numbers) == len(set(numbers)) >= 95 and max(numbers) <= 99
    number += 1; result = phone.ask(do='burst', id=number, count=300, size=1200, service=4, port=7898, way='network')
    ids, numbers, sizes = arrived(); print('network', result, len(numbers))
    assert result['sent'] == 300 and 'error' not in result and ids == {number} and sizes == {1200} and len(set(numbers)) >= 290
    print('PASS the iPhone sends bursts in every class and way')
    # Here the system does not let the app send to a group. It must say so instead of hanging.
    for way in ('socket', 'connected', 'network'):
        for group in ('ff02::1', 'ff12::686c'):
            start = time.time(); result = phone.ask(do='burst', id=99, count=10, size=1200, service=0, port=7898, way=way, group=group)
            print(way, group, result, round(time.time() - start, 1), 's'); assert result['sent'] == 10 or result['error'], result
    print('PASS the iPhone says how sending to everybody went')
    assert phone.ask(do='dial', tag=9, count=4, service=3) == {'dialing': 4}
    more = [Phone(server) for _ in range(4)]; assert {one.hello['tag'] for one in more} == {'9'}
    for one in more: one.link.sendall(b'D' + (1_000_000).to_bytes(4, 'big'))
    for one in more: assert one.read(1_000_000) == pattern(1_000_000); one.link.close()
    print('PASS the iPhone opens more connections')
    phone.order(do='nonsense'); assert phone.link.recv(1) == b'', 'an unknown order must end the connection'
    start = time.time(); assert Phone(server).hello['tag'] == '0'; print('PASS the iPhone comes back after', round(time.time() - start, 1), 's')
finally:
    name.terminate()
