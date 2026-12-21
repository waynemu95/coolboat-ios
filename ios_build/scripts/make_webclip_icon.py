#!/usr/bin/env python3
"""从现有高清图标生成 iOS Web Clip 用的 180x180 apple-touch-icon。"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from resize_icon import decode_rgb, encode_rgb, read_chunks  # noqa: E402

SIZE = 180


def main():
    src = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[2] / "android_build" / "icon3d-clean.png"
    dst = Path(sys.argv[2]) if len(sys.argv) > 2 else Path(__file__).resolve().parents[2] / "webclip-icon.png"
    width, height, rows = decode_rgb(read_chunks(src.read_bytes()))
    out = []
    for y in range(SIZE):
        sy = min(height - 1, (y * height) // SIZE)
        line = bytearray(SIZE * 3)
        for x in range(SIZE):
            sx = min(width - 1, (x * width) // SIZE)
            line[x * 3:x * 3 + 3] = rows[sy][sx * 3:sx * 3 + 3]
        out.append(line)
    dst.write_bytes(encode_rgb(SIZE, SIZE, out))
    print(f"{src.name} {width}x{height} -> {dst.name} {SIZE}x{SIZE} ({dst.stat().st_size} B)")


if __name__ == "__main__":
    main()
