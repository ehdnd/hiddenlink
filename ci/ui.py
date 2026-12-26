"""에뮬레이터 화면에서 글자를 찾아 누르거나 읽는다. 사용법: ui.py tap|find|text <정규식> [기다릴 초]"""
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
    """보이지 않으면 조금씩 내려 가며 찾는다."""
    width, height = map(int, re.findall(r"(\d+)x(\d+)", adb("shell", "wm", "size"))[-1])
    deadline = time.monotonic() + seconds
    while True:
        for label, box in nodes():
            if re.search(pattern, label):
                return label, box
        if time.monotonic() > deadline:
            return None
        middle = str(width // 2)
        adb("shell", "input", "swipe", middle, str(height * 7 // 10), middle, str(height * 4 // 10), "300")
        time.sleep(0.7)


def main():
    action, pattern = sys.argv[1:3]
    if action == "text":
        for label, _ in nodes():
            print(label)
        return
    found = find(pattern, float(sys.argv[3]) if len(sys.argv) > 3 else 8)
    if not found:
        sys.exit(f"화면에 없음: {pattern}")
    label, (left, top, right, bottom) = found
    print(label)
    if action == "tap":
        adb("shell", "input", "tap", str((left + right) // 2), str((top + bottom) // 2))


main()
