"""Plays the iPhone app's experiment page on the emulator's virtual Bluetooth: scans and advertises at the same time and
answers the commands of LabResponder.swift. Android's side of the emulated radio takes about 210 kbit/s and drops what
comes faster while the emulator is busy, so everything is paced below that.  usage: phone.py <transport>"""
import asyncio, sys, time
from bumble import hci
from bumble.core import AdvertisingData, UUID
from bumble.device import Device, Peer
from bumble.gatt import Service, Characteristic
from bumble.l2cap import LeCreditBasedChannelSpec
from bumble.transport import open_transport

TABLET = UUID('7a1c0001-5d2b-4e0a-9c57-3f4b8b2d9e10')
PHONE = UUID('7a1c0011-5d2b-4e0a-9c57-3f4b8b2d9e10')
PSM = UUID('abdd3056-28fa-441d-a470-55a75a52553a')
SPEC = dict(mtu=2048, mps=1004, max_credits=64)
KBITS = 160
UNIT = 240

def say(*a): print(f'{time.strftime("%H:%M:%S")} phone:', *a, flush=True)
def pattern(start, count): return bytes((i * 31 + (i >> 8)) & 255 for i in range(start, start + count))

class Responder:
    """The same rules as LabResponder.swift."""
    def __init__(self, channel, name):
        self.channel, self.name, self.command = channel, name, b''
        self.expected = self.position = 0; self.wrong = 0xffffffff
        self.queue = asyncio.Queue(); channel.sink = self.queue.put_nowait
        self.received = self.sent = 0; self.closed = asyncio.Event()
        channel.on('close', lambda: (self.queue.put_nowait(None), self.closed.set()))
        self.free_at = 0
    async def send(self, data):
        for i in range(0, len(data), UNIT):
            piece = data[i:i + UNIT]; now = time.monotonic()
            if self.free_at > now: await asyncio.sleep(self.free_at - now)
            self.free_at = max(self.free_at, now) + len(piece) * 8 / KBITS / 1000
            self.channel.write(piece); self.sent += len(piece)
        await self.channel.drain()
    async def run(self):
        say(self.name, 'open', 'tablet mtu', self.channel.peer_mtu, 'mps', self.channel.peer_mps)
        while (data := await self.queue.get()) is not None:
            self.received += len(data)
            while data:
                if self.position < self.expected:
                    part, data = data[:self.expected - self.position], data[self.expected - self.position:]
                    good = pattern(self.position, len(part))
                    if part != good and self.wrong == 0xffffffff:
                        self.wrong = self.position + next(i for i in range(len(part)) if part[i] != good[i])
                    self.position += len(part)
                    if self.position == self.expected:
                        await self.send(b'K' + self.wrong.to_bytes(4, 'big')); self.expected = self.position = 0; self.wrong = 0xffffffff
                    continue
                self.command += data[:1]; data = data[1:]; kind = self.command[:1]
                if kind == b'E' and len(self.command) == 2: await self.send(self.command[1:]); self.command = b''
                elif kind in b'DU' and len(self.command) == 5:
                    size = int.from_bytes(self.command[1:], 'big'); self.command = b''
                    if kind == b'D': await self.send(pattern(0, size))
                    else: self.expected = size
                elif kind not in (b'E', b'D', b'U'): say(self.name, 'unknown command', self.command); return
        say(self.name, 'closed, received', self.received, 'sent', self.sent)

async def main():
    async with await open_transport(sys.argv[1]) as t:
        device = Device.with_hci('iPhone', hci.Address('F0:F1:F2:F3:F4:F5'), t.source, t.sink)
        device.le_enabled = True
        tasks = set()
        def start(channel, name):
            responder = Responder(channel, name); tasks.add(asyncio.ensure_future(responder.run())); return responder
        server = device.create_l2cap_server(LeCreditBasedChannelSpec(**SPEC), lambda c: start(c, '2'))
        device.add_service(Service(PHONE, [Characteristic(PSM, Characteristic.Properties.READ, Characteristic.READABLE, server.psm.to_bytes(2, 'little'))]))
        await device.power_on()
        data = bytes(AdvertisingData([(AdvertisingData.FLAGS, bytes([6])), (AdvertisingData.COMPLETE_LIST_OF_128_BIT_SERVICE_CLASS_UUIDS, bytes(PHONE))]))
        found = asyncio.Queue()
        def seen(a):
            uuids = a.data.get(AdvertisingData.COMPLETE_LIST_OF_128_BIT_SERVICE_CLASS_UUIDS) or a.data.get(AdvertisingData.INCOMPLETE_LIST_OF_128_BIT_SERVICE_CLASS_UUIDS) or []
            if TABLET in uuids: found.put_nowait(a.address)
        device.on('advertisement', seen)
        # An iPhone goes on advertising while it is connected; an advertiser here stops at every connection.
        async def advertise(*_):
            if not device.is_advertising: await device.start_advertising(advertising_data=data)
        def connected(c):
            tasks.add(asyncio.ensure_future(advertise()))
            if c.role == hci.Role.PERIPHERAL:
                say('2 connected'); c.on('disconnection', lambda reason: say('2 disconnected, reason', reason))
        device.on('connection', connected)
        await advertise()
        say('advertising and scanning')
        while True:
            while not found.empty(): found.get_nowait()
            await device.start_scanning()
            address = await found.get()
            await device.stop_scanning()
            say('1 found the tablet')
            try:
                connection = await device.connect(address, timeout=20)
                gone = asyncio.Event(); connection.on('disconnection', lambda reason: gone.set())
                peer = Peer(connection)
                await peer.discover_all()
                c = [c for x in peer.services if x.uuid == TABLET for c in x.characteristics if c.uuid == PSM][0]
                psm = int.from_bytes(await c.read_value(), 'little')
                channel = await connection.create_l2cap_channel(LeCreditBasedChannelSpec(psm=psm, **SPEC))
                responder = start(channel, '1')
                await asyncio.wait([asyncio.ensure_future(responder.closed.wait()), asyncio.ensure_future(gone.wait())], return_when=asyncio.FIRST_COMPLETED)
                say('1 disconnected by', 'the tablet' if gone.is_set() else 'the iPhone')
                if not gone.is_set(): await connection.disconnect()
            except Exception as e: say('1 failed', repr(e))

asyncio.run(main())
