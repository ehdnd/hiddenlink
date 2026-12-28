#!/usr/bin/env python3
"""앱 아이콘을 그린다. 바깥으로 갈수록 숨는 Wi-Fi 부채꼴.  사용법: make-icon.py 크기 파일.png"""
import math
import struct
import sys
import zlib

TOP, BOTTOM, WHITE = (62, 99, 221), (32, 41, 112), (255, 255, 255)
CENTER = (0.5, 0.74)
STROKE = 0.085
ARCS = [(0.18, 1.0), (0.335, 0.62), (0.49, 0.28)]  # 반지름, 진하기


def mix(a, b, amount):
    return tuple(x + (y - x) * amount for x, y in zip(a, b))


def distance_to_arc(x, y, radius):
    """위쪽 90도만 있는 호까지의 거리. x, y는 중심 기준이고 위쪽이 양수."""
    if y >= abs(x):
        return abs(math.hypot(x, y) - radius)
    end = radius * math.sqrt(0.5)
    return math.hypot(abs(x) - end, y - end)


def pixel(column, row, size):
    x, y = (column + 0.5) / size, (row + 0.5) / size
    color = mix(TOP, BOTTOM, y)
    dx, dy = x - CENTER[0], CENTER[1] - y
    shapes = [(math.hypot(dx, dy) - 0.065, 1.0)]
    shapes += [(distance_to_arc(dx, dy, radius) - STROKE / 2, opacity) for radius, opacity in ARCS]
    for distance, opacity in shapes:
        coverage = min(max(0.5 - distance * size, 0), 1)
        color = mix(color, WHITE, coverage * opacity)
    return bytes(round(value) for value in color)


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def main():
    size, path = int(sys.argv[1]), sys.argv[2]
    rows = b"".join(b"\0" + b"".join(pixel(column, row, size) for column in range(size)) for row in range(size))
    with open(path, "wb") as file:
        file.write(b"\x89PNG\r\n\x1a\n"
                   + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
                   + chunk(b"IDAT", zlib.compress(rows, 9))
                   + chunk(b"IEND", b""))


if __name__ == "__main__":
    main()
