"""A slow, lossy cellular link: tun pdp_ip3 in the namespace ios, tun wan3 in net, and this program in between.

Usage: lossylink.py DELAY_MS LOSS_PERCENT      (each way)

It does not depend on tc netem, which many kernels lack.
"""

import collections
import fcntl
import os
import random
import select
import struct
import subprocess
import sys
import time

TUNSETIFF, IFF_TUN, IFF_NO_PI = 0x400454CA, 0x0001, 0x1000


def tun(namespace, name, address):
    with open("/var/run/netns/" + namespace) as target:
        os.setns(target.fileno(), os.CLONE_NEWNET)
    fd = os.open("/dev/net/tun", os.O_RDWR | os.O_NONBLOCK)
    fcntl.ioctl(fd, TUNSETIFF, struct.pack("16sH22x", name.encode(), IFF_TUN | IFF_NO_PI))
    subprocess.run(["ip", "addr", "add", address, "dev", name], check=True)
    subprocess.run(["ip", "link", "set", name, "txqueuelen", "5000", "up"], check=True)
    return fd


def main(delay, loss):
    phone = tun("ios", "pdp_ip3", "10.64.3.2/30")
    for option in "metric", "table":
        subprocess.run(["ip", "route", "add", "default", "via", "10.64.3.1", "dev", "pdp_ip3", option, "103"], check=True)
    internet = tun("net", "wan3", "10.64.3.1/30")
    print("ready", flush=True)

    other = {phone: internet, internet: phone}
    waiting = collections.deque()  # (due, packet, where to)
    while True:
        timeout = max(0, waiting[0][0] - time.monotonic()) if waiting else None
        for source in select.select(other, [], [], timeout)[0]:
            for _ in range(100):
                try:
                    packet = os.read(source, 65535)
                except BlockingIOError:
                    break
                if random.random() >= loss:
                    waiting.append((time.monotonic() + delay, packet, other[source]))
        while waiting and waiting[0][0] <= time.monotonic():
            _, packet, target = waiting.popleft()
            os.write(target, packet)


if __name__ == "__main__":
    main(float(sys.argv[1]) / 1000, float(sys.argv[2]) / 100)
