"""탭의 데이터 사용량에 기록된 바이트를 네트워크 종류별로 더한다.

사용법: adb shell dumpsys netstats --full | netstats.py <종류> [uid]
종류: 1 = Wi-Fi, 17 = VPN. uid를 주면 그 앱이 쓴 양만 센다.
"""
import re
import sys


def recorded(dump, wanted_type, wanted_uid=None):
    total = {}
    section, counts = "", False
    for line in dump.splitlines():
        if title := re.match(r"(\w[\w ]*) stats:", line):
            section, counts = title[1], False
        elif ident := re.search(r"ident=\[(.*)\] uid=(-?\d+) ", line):
            types = re.findall(r"type=(-?\d+)", ident[1])
            counts = wanted_type in types and (wanted_uid is None or ident[2] == wanted_uid)
        elif counts and (bucket := re.search(r"\brb=(\d+) .*\btb=(\d+)", line)):
            total[section] = total.get(section, 0) + int(bucket[1]) + int(bucket[2])
    return total


if __name__ == "__main__":
    found = recorded(sys.stdin.read(), *sys.argv[1:3])
    # 앞의 둘은 탭 전체의 양, 셋째는 앱마다 센 양을 더한 것이다.
    print(found.get("UID", 0) if len(sys.argv) > 2 else " ".join(str(found.get(s, 0)) for s in ("Dev", "Xt", "UID")))
