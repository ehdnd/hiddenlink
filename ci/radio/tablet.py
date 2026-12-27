"""탭의 앱 노릇: 진짜 엔진으로 아이폰에 연결하고, 멈추라고 할 때까지 인터넷에서 계속 내려받는다.

사용법: ip netns exec tab python3 tablet.py <엔진> <연결 코드> <기록 폴더> <받을 주소>
"""

import os
import sys
import time
import urllib.request

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../bench"))
from fakeapp import FakeApp

engine, code, work, url = sys.argv[1:]
app = FakeApp(engine, os.path.join(work, "engine.log"))
app.config(7890, code)
app.nets("192.168.49.1")
app.establish()
print("아이폰을 찾고 연결하는 데 %.1f초" % app.wait(30, state="up"), flush=True)
while True:
    started, size = time.monotonic(), 0
    with urllib.request.urlopen(url, timeout=20) as response:
        while data := response.read(1 << 16):
            size += len(data)
    print("받음 %d바이트, %.0f Mbit/s" % (size, size * 8e-6 / (time.monotonic() - started)), flush=True)
