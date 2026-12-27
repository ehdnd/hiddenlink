"""Plays the iPhone: opens an L2CAP channel with the probe app in either role.
usage: peer.py <transport> central|peripheral [--no-phy] [--pace KBIT/S] [--sdu BYTES]"""
import asyncio, sys, time
from bumble import hci
from bumble.core import AdvertisingData, UUID
from bumble.device import Device, Peer
from bumble.gatt import Service, Characteristic
from bumble.l2cap import LeCreditBasedChannelSpec
from bumble.transport import open_transport

SERVICE = UUID('7a1c0001-5d2b-4e0a-9c57-3f4b8b2d9e10')
PSM = UUID('7a1c0002-5d2b-4e0a-9c57-3f4b8b2d9e10')
TOTAL = 256 * 1024
SPEC = dict(mtu=2048, mps=1004, max_credits=64)

def option(name): return int(sys.argv[sys.argv.index(name) + 1]) if name in sys.argv else 0

def say(*a): print(f'{time.strftime("%H:%M:%S")} peer:', *a, flush=True)

async def measure(channel):
    say('channel open', 'peer mtu', channel.peer_mtu, 'peer mps', channel.peer_mps, 'credits', channel.credits)
    got = bytearray(); done = asyncio.Event()
    def sink(data):
        got.extend(data)
        if len(got) >= TOTAL: done.set()
    channel.sink = sink
    data = bytes((i * 31) & 255 for i in range(TOTAL))
    start = time.monotonic()
    pace, sdu = option('--pace'), option('--sdu') or channel.peer_mtu
    for i in range(0, TOTAL, sdu):
        channel.write(data[i:i + sdu])
        if pace:  # a real radio never delivers faster than about 1400 kbit/s
            wait = start + (i + sdu) * 8 / pace / 1000 - time.monotonic()
            if wait > 0: await asyncio.sleep(wait)
    await channel.drain()
    say('sent all', round(time.monotonic() - start, 2), 's')
    await asyncio.wait_for(done.wait(), 120)
    say('received', len(got), 'same', bytes(got) == data, round(time.monotonic() - start, 2), 's')
    channel.write(b'\x07')
    await channel.drain()
    await asyncio.sleep(2)

async def main():
    transport, role = sys.argv[1:3]
    async with await open_transport(transport) as t:
        device = Device.with_hci('iPhone', hci.Address('F0:F1:F2:F3:F4:F5' if role == 'central' else 'F0:F1:F2:F3:F4:F6'), t.source, t.sink)
        device.le_enabled = True
        if role == 'peripheral':
            opened = asyncio.get_running_loop().create_future()
            server = device.create_l2cap_server(LeCreditBasedChannelSpec(**SPEC), lambda c: opened.set_result(c))
            say('psm', server.psm)
            device.add_service(Service(SERVICE, [Characteristic(PSM, Characteristic.Properties.READ, Characteristic.READABLE, server.psm.to_bytes(2, 'little'))]))
            await device.power_on()
            data = bytes(AdvertisingData([(AdvertisingData.FLAGS, bytes([6])), (AdvertisingData.COMPLETE_LIST_OF_128_BIT_SERVICE_CLASS_UUIDS, bytes(SERVICE))]))
            await device.start_advertising(advertising_data=data, auto_restart=False)
            say('advertising')
            channel = await asyncio.wait_for(opened, 90)
        else:
            await device.power_on()
            found = asyncio.get_running_loop().create_future()
            def seen(a):
                uuids = a.data.get(AdvertisingData.COMPLETE_LIST_OF_128_BIT_SERVICE_CLASS_UUIDS) or a.data.get(AdvertisingData.INCOMPLETE_LIST_OF_128_BIT_SERVICE_CLASS_UUIDS) or []
                if SERVICE in uuids and not found.done():
                    say('found', a.address, 'rssi', a.rssi, 'name', a.data.get(AdvertisingData.COMPLETE_LOCAL_NAME)); found.set_result(a.address)
            device.on('advertisement', seen)
            await device.start_scanning()
            address = await asyncio.wait_for(found, 60)
            await device.stop_scanning()
            connection = await device.connect(address, timeout=30)
            say('connected', connection)
            if '--no-phy' not in sys.argv:
                try:
                    await connection.set_phy([hci.Phy.LE_2M], [hci.Phy.LE_2M]); say('phy', await connection.get_phy())
                except Exception as e: say('phy failed', repr(e))
            peer = Peer(connection)
            await peer.request_mtu(247)
            await peer.discover_all()
            say('services', [str(x.uuid) for x in peer.services])
            c = [c for x in peer.services if x.uuid == SERVICE for c in x.characteristics if c.uuid == PSM][0]
            psm = int.from_bytes(await c.read_value(), 'little')
            say('psm', psm)
            channel = await connection.create_l2cap_channel(LeCreditBasedChannelSpec(psm=psm, **SPEC))
        await measure(channel)

asyncio.run(main())
