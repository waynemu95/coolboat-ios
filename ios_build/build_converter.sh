#!/usr/bin/env bash
# 在 Mac 上从源码重建 Kindling 转换引擎 XCFramework（一般无需运行，工程已附带预编译库）。
# 产出：CoolBoat/Frameworks/KindleConv.xcframework
# 前置：Xcode 命令行工具 + Rust >= 1.89（kindling-mobi/zip 已要求 rustc 1.89）。
# 注意：iOS 交叉编译三个目标名是 aarch64-apple-ios / aarch64-apple-ios-sim / x86_64-apple-ios
#       （x86_64 模拟器目标不带 -sim 后缀，写错会报 "does not support target"）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
CONV="$ROOT/native/converter"
OUT="$ROOT/CoolBoat/Frameworks/KindleConv.xcframework"
BUILD="$CONV/target/ios-universal"

command -v rustup >/dev/null 2>&1 || { echo "错误：未找到 rustup，请先安装 Rust https://rustup.rs"; exit 1; }
command -v xcodebuild >/dev/null 2>&1 || { echo "错误：未找到 xcodebuild，请安装 Xcode 命令行工具"; exit 1; }

rust_major=$(rustc --version | grep -oE '[0-9]+\.[0-9]+' | head -1 | cut -d. -f1)
rust_minor=$(rustc --version | grep -oE '[0-9]+\.[0-9]+' | head -1 | cut -d. -f2)
if [ "$rust_major" -lt 1 ] || { [ "$rust_major" -eq 1 ] && [ "$rust_minor" -lt 89 ]; }; then
  echo "错误：需要 Rust >= 1.89（当前 $(rustc --version)），请 rustup update stable"; exit 1
fi

echo "==> 安装 iOS Rust 编译目标"
rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios

echo "==> 编译 device (arm64)"
cargo build --release --manifest-path "$CONV/Cargo.toml" --target aarch64-apple-ios

echo "==> 编译 simulator (arm64 + x86_64)"
cargo build --release --manifest-path "$CONV/Cargo.toml" --target aarch64-apple-ios-sim
cargo build --release --manifest-path "$CONV/Cargo.toml" --target x86_64-apple-ios

mkdir -p "$BUILD"
echo "==> 合并模拟器静态库"
lipo -create \
  "$CONV/target/aarch64-apple-ios-sim/release/libkindleconv.a" \
  "$CONV/target/x86_64-apple-ios/release/libkindleconv.a" \
  -output "$BUILD/libkindleconv-sim.a"

echo "==> 生成 XCFramework"
rm -rf "$OUT"
xcodebuild -create-xcframework \
  -library "$CONV/target/aarch64-apple-ios/release/libkindleconv.a" -headers "$CONV/include" \
  -library "$BUILD/libkindleconv-sim.a" -headers "$CONV/include" \
  -output "$OUT"

echo "==> 完成：$OUT"
echo "现在用 Xcode 打开 CoolBoat.xcodeproj 即可编译（首次需选 Team 签名）。"
