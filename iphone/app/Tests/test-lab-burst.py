#!/usr/bin/env python3
"""Sends to everybody with the experiment's own code. macOS lets only root do that without asking the person, so this part
runs outside the simulator and with sudo.  usage: test-lab-burst.py <program>"""
import json, socket, struct, subprocess, sys

lo = socket.if_nametoindex('lo0')
hear = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM); hear.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 << 20)
hear.bind(('::', 7896)); hear.settimeout(1)
for group in ('ff02::1', 'ff12::686c', 'ff02::fb'): hear.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_JOIN_GROUP, socket.inet_pton(socket.AF_INET6, group) + struct.pack('I', lo))
for group in ('ff02::1', 'ff12::686c', 'ff02::fb'):
    for service, way in ((0, []), (4, []), (0, ['connected'])):
        result = json.loads(subprocess.check_output([sys.argv[1], group, '7896', 'lo0', '200', '1200', str(service), *way])); numbers = []
        try:
            while True: data = hear.recv(4096); assert len(data) == 1200 and data[:2] == b'\0\x07'; numbers.append(int.from_bytes(data[2:6], 'big'))
        except TimeoutError: pass
        print(group, service, way, result, len(numbers)); assert result['sent'] == 200 and 'error' not in result and len(set(numbers)) >= 190
print('PASS the experiment sends to everybody when the system lets it')
