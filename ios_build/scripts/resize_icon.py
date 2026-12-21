#!/usr/bin/env python3
"""把现有的 2048x2048 RGB PNG 图标缩小成 iOS 需要的 1024x1024。"""
import struct
import sys
import zlib
from pathlib import Path

SIGNATURE = b"\x89PNG\r\n\x1a\n"


def read_chunks(data: bytes):
    if not data.startswith(SIGNATURE):
        raise ValueError("不是 PNG 文件")
    pos = 8
    chunks = []
    while pos < len(data):
        (length,) = struct.unpack(">I", data[pos:pos + 4])
        ctype = data[pos + 4:pos + 8]
        body = data[pos + 8:pos + 8 + length]
        crc = data[pos + 8 + length:pos + 12 + length]
        chunks.append((ctype, body, crc))
        pos += 12 + length
    return chunks


def chunk(ctype: bytes, body: bytes) -> bytes:
    return struct.pack(">I", len(body)) + ctype + body + struct.pack(">I", zlib.crc32(ctype + body) & 0xFFFFFFFF)


def paeth(a, b, c):
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    return a if pa <= pb and pa <= pc else (b if pb <= pc else c)


def decode_rgb(chunks):
    ihdr = next(body for t, body, _ in chunks if t == b"IHDR")
    width, height, depth, color, comp, filt, interlace = struct.unpack(">IIBBBBB", ihdr)
    if (depth, color, comp, filt, interlace) != (8, 2, 0, 0, 0):
        raise ValueError(f"不支持的 PNG 格式: {depth}/{color}/{comp}/{filt}/{interlace}")
    raw = zlib.decompress(b"".join(body for t, body, _ in chunks if t == b"IDAT"))
    stride = width * 3
    rows = []
    prev = bytearray(stride)
    pos = 0
    for _ in range(height):
        mode = raw[pos]
        line = bytearray(raw[pos + 1:pos + 1 + stride])
        pos += 1 + stride
        for i in range(stride):
            a = line[i - 3] if i >= 3 else 0
            b = prev[i]
            c = prev[i - 3] if i >= 3 else 0
            if mode == 1:
                line[i] = (line[i] + a) & 255
            elif mode == 2:
                line[i] = (line[i] + b) & 255
            elif mode == 3:
                line[i] = (line[i] + ((a + b) // 2)) & 255
            elif mode == 4:
                line[i] = (line[i] + paeth(a, b, c)) & 255
            elif mode != 0:
                raise ValueError(f"未知的滤波方式 {mode}")
        rows.append(line)
        prev = line
    return width, height, rows


def encode_rgb(width, height, rows):
    raw = bytearray()
    for line in rows:
        raw.append(0)
        raw.extend(line)
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    out = SIGNATURE + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(raw), 9)) + chunk(b"IEND", b"")
    return out


def main():
    src = Path(sys.argv[1])
    dst = Path(sys.argv[2])
    width, height, rows = decode_rgb(read_chunks(src.read_bytes()))
    if width % 2 or height % 2:
        raise ValueError("源图宽高必须是偶数")
    w2, h2 = width // 2, height // 2
    out = []
    for y in range(h2):
        top, bottom = rows[y * 2], rows[y * 2 + 1]
        line = bytearray(w2 * 3)
        for x in range(w2):
            for c in range(3):
                total = 0
                for yy in (top, bottom):
                    for xx in (x * 2, x * 2 + 1):
                        total += yy[xx * 3 + c]
                line[x * 3 + c] = total // 4
        out.append(line)
    dst.write_bytes(encode_rgb(w2, h2, out))
    print(f"{src.name} {width}x{height} -> {dst.name} {w2}x{h2}")


if __name__ == "__main__":
    main()
