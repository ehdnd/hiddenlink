"""에뮬레이터 화면에서 글자를 찾아 누르거나 읽는다.

사용법: ui.py tap|find|text <정규식> [기다릴 초]
       ui.py expand <알림에 있는 글자의 정규식>
"""
import html
import re
import subprocess
import sys
import time


def adb(*args):
    return subprocess.run(["adb", *args], capture_output=True, text=True, errors="replace").stdout


def nodes():
    screen = adb("exec-out", "uiautomator", "dump", "--compressed", "/dev/tty")
    for tag in re.findall(r"<node [^>]*>", screen):
        attributes = {k: html.unescape(v) for k, v in re.findall(r'([\w-]+)="([^"]*)"', tag)}
        label = attributes.get("text") or attributes.get("content-desc") or ""
        if label:
            yield label, [int(n) for n in re.findall(r"\d+", attributes["bounds"])]


def find(pattern, seconds):
    """보이지 않으면 조금씩 내려 가며 찾고, 끝까지 내려갔으면 도로 올라가며 찾는다."""
    width, height = map(int, re.findall(r"(\d+)x(\d+)", adb("shell", "wm", "size"))[-1])
    deadline = time.monotonic() + seconds
    x, start, end = width // 2, height * 7 // 10, height * 4 // 10
    before = None
    while True:
        shown = list(nodes())
        for label, box in shown:
            if re.search(pattern, label):
                return label, box
        if time.monotonic() > deadline:
            return None
        if before is None:  # 화면이 넘어가는 중이었을 수 있으니 한 번은 그대로 두고 다시 본다
            before = []
        else:
            if shown == before:
                start, end = end, start
            before = shown
            adb("shell", "input", "swipe", *map(str, (x, start, x, end)), "300")
        time.sleep(0.7)


def expand(pattern):
    """접힌 알림이면 그 옆의 화살표를 누른다."""
    labels = list(nodes())
    rows = [box[1] for label, box in labels if re.search(pattern, label)]
    arrows = [box for label, box in labels if re.fullmatch("펼치기|Expand", label)]
    if rows and arrows:
        left, top, right, bottom = min(arrows, key=lambda box: abs(box[1] - rows[0]))
        if abs(top - rows[0]) < 60:
            adb("shell", "input", "tap", str((left + right) // 2), str((top + bottom) // 2))


def main():
    action, pattern = sys.argv[1:3]
    if action == "text":
        for label, _ in nodes():
            print(label)
        return
    if action == "expand":
        return expand(pattern)
    found = find(pattern, float(sys.argv[3]) if len(sys.argv) > 3 else 8)
    if not found:
        sys.exit(f"화면에 없음: {pattern}")
    label, (left, top, right, bottom) = found
    print(label)
    if action == "tap":
        adb("shell", "input", "tap", str((left + right) // 2), str((top + bottom) // 2))


main()
