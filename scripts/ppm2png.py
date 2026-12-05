#!/usr/bin/env python3
"""scripts/ppm2png.py —— 把 PPM(P6) 转成 PNG（零依赖，仅标准库）

用途：WSLg 环境下没有 ImageMagick/Pillow 时，配合 native/src/test/x11_capture.c
生成可提交、可人工比对的截图。

用法：python3 scripts/ppm2png.py shot.ppm shot.png
"""
import struct
import sys
import zlib


def read_ppm(path):
    with open(path, "rb") as f:
        data = f.read()
    idx = 0

    def token():
        nonlocal idx
        while idx < len(data) and data[idx:idx + 1].isspace():
            idx += 1
        start = idx
        while idx < len(data) and not data[idx:idx + 1].isspace():
            idx += 1
        return data[start:idx]

    magic = token()
    if magic != b"P6":
        raise ValueError("only binary PPM (P6) is supported, got %r" % (magic,))
    width = int(token())
    height = int(token())
    maxval = int(token())
    if maxval != 255:
        raise ValueError("only maxval 255 is supported")
    idx += 1
    pixels = data[idx:idx + width * height * 3]
    if len(pixels) != width * height * 3:
        raise ValueError("truncated PPM payload")
    return width, height, pixels


def write_png(path, width, height, pixels):
    raw = bytearray()
    for y in range(height):
        raw.append(0)  # filter type 0 (None)
        raw += pixels[y * width * 3:(y + 1) * width * 3]
    compressed = zlib.compress(bytes(raw), 6)

    def chunk(tag, payload):
        return (struct.pack(">I", len(payload)) + tag + payload +
                struct.pack(">I", zlib.crc32(tag + payload) & 0xFFFFFFFF))

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n")
        f.write(chunk(b"IHDR", ihdr))
        f.write(chunk(b"IDAT", compressed))
        f.write(chunk(b"IEND", b""))


def main():
    if len(sys.argv) != 3:
        print("usage: ppm2png.py in.ppm out.png", file=sys.stderr)
        return 1
    width, height, pixels = read_ppm(sys.argv[1])
    write_png(sys.argv[2], width, height, pixels)
    print("png %dx%d -> %s" % (width, height, sys.argv[2]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
