#!/usr/bin/env python3
"""把交叉编译得到的三个静态库组装成 KindleConv.xcframework。

在 Windows 上无法运行 xcodebuild/lipo，因此这里直接生成标准 XCFramework 目录：
  - ios-arm64/                     device 静态库 (arm64)
  - ios-arm64_x86_64-simulator/    simulator 静态库 (arm64 + x86_64 fat)
每个库附上头文件与 module.modulemap。XCFramework 本质是带 Info.plist 的文件夹，
Xcode 能直接识别，无需 xcodebuild -create-xcframework。
"""
import struct
import shutil
import plistlib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CONV = ROOT / "native" / "converter"
TARGET = CONV / "target"
INCLUDE = CONV / "include"
OUT = ROOT / "CoolBoat" / "Frameworks" / "KindleConv.xcframework"

DEVICE = TARGET / "aarch64-apple-ios" / "release" / "libkindleconv.a"
SIM_ARM = TARGET / "aarch64-apple-ios-sim" / "release" / "libkindleconv.a"
SIM_X86 = TARGET / "x86_64-apple-ios" / "release" / "libkindleconv.a"

CPU_ARM64 = 0x0100000C   # CPU_TYPE_ARM64
CPU_X86_64 = 0x01000007
SUBTYPE_ALL = 3          # CPU_SUBTYPE_ARM64_ALL / X86_64_ALL


def make_fat(entries):
    """entries: [(cputype, cpusubtype, bytes)] -> Mach-O universal (fat) 二进制。"""
    n = len(entries)
    # fat_header: magic 0xCAFEBABE (大端), nfat_arch
    header_size = 8 + 20 * n
    offset = header_size
    blobs = []
    for cputype, subtype, data in entries:
        # 对齐到 2^12 (4KB) 边界，和 lipo 一致
        aligned = (offset + 0x3FFF) & ~0x3FFF
        pad = aligned - offset
        offset = aligned + len(data)
        blobs.append((cputype, subtype, aligned, len(data), data))
    out = bytearray()
    out += struct.pack(">II", 0xCAFEBABE, n)
    for cputype, subtype, off, size, _ in blobs:
        out += struct.pack(">iiIII", cputype, subtype, off, size, 14)  # align=2^14
    for _, _, _, _, data in blobs:
        out += data
    return bytes(out)


def main():
    for p in (DEVICE, SIM_ARM, SIM_X86):
        if not p.exists():
            raise SystemExit(f"缺少静态库：{p}（请先运行交叉编译）")

    if OUT.exists():
        shutil.rmtree(OUT)
    dev_dir = OUT / "ios-arm64"
    sim_dir = OUT / "ios-arm64_x86_64-simulator"
    dev_dir.mkdir(parents=True)
    (sim_dir / "Headers").mkdir(parents=True)
    (dev_dir / "Headers").mkdir(parents=True)

    shutil.copy2(DEVICE, dev_dir / "libkindleconv.a")
    fat = make_fat([
        (CPU_ARM64, SUBTYPE_ALL, SIM_ARM.read_bytes()),
        (CPU_X86_64, SUBTYPE_ALL, SIM_X86.read_bytes()),
    ])
    (sim_dir / "libkindleconv.a").write_bytes(fat)

    for h in INCLUDE.iterdir():
        if h.is_file():
            shutil.copy2(h, dev_dir / "Headers" / h.name)
            shutil.copy2(h, sim_dir / "Headers" / h.name)

    plist = {
        "CFBundlePackageType": "XFWK",
        "XCFrameworkFormatVersion": "1.0",
        "Libraries": [
            {
                "Architecture": "arm64",
                "HeadersPath": "Headers",
                "LibraryIdentifier": "ios-arm64",
                "LibraryPath": "libkindleconv.a",
                "SupportedPlatform": "ios",
            },
            {
                "Architecture": ["arm64", "x86_64"],
                "HeadersPath": "Headers",
                "LibraryIdentifier": "ios-arm64_x86_64-simulator",
                "LibraryPath": "libkindleconv.a",
                "SupportedPlatform": "ios",
                "SupportedPlatformVariant": "simulator",
            },
        ],
    }
    with open(OUT / "Info.plist", "wb") as f:
        plistlib.dump(plist, f)

    print(f"XCFramework 已生成：{OUT}")
    print(f"  device : {(dev_dir / 'libkindleconv.a').stat().st_size} bytes")
    print(f"  sim fat: {len(fat)} bytes")


if __name__ == "__main__":
    main()
