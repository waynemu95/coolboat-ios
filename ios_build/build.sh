#!/usr/bin/env bash
# 在 Mac 上运行：生成网页资源、编译 Kindling 转换引擎、校验工程，然后打开 Xcode。
set -euo pipefail
cd "$(dirname "$0")"

PYTHON="${PYTHON:-python3}"

if [ ! -f CoolBoat/Assets.xcassets/AppIcon.appiconset/Icon-1024.png ]; then
  "$PYTHON" scripts/resize_icon.py ../android_build/icon3d-clean.png \
    CoolBoat/Assets.xcassets/AppIcon.appiconset/Icon-1024.png
fi

"$PYTHON" scripts/generate_assets.py
"$PYTHON" scripts/validate_project.py

# 转换引擎：优先使用已编译好的 XCFramework（Windows 交叉编译产出，随工程附带）。
XCF="CoolBoat/Frameworks/KindleConv.xcframework"
if [ -f "$XCF/Info.plist" ]; then
  echo ""
  echo "==> 检测到预编译的 KindleConv.xcframework，跳过 Rust 编译。"
  echo "    如需从源码重建（要求 Rust >= 1.89 + Xcode），运行：bash build_converter.sh"
elif command -v cargo >/dev/null 2>&1 && command -v xcodebuild >/dev/null 2>&1; then
  echo ""
  echo "==> 未发现预编译库，检测到 Rust + Xcode，从源码编译 Kindling 转换引擎"
  bash build_converter.sh
else
  echo ""
  echo "提示：未检测到 Rust/Xcode，跳过转换引擎编译。"
  echo "      安装 Rust(https://rustup.rs) 后重跑本脚本即可启用 EPUB→AZW3。"
fi

echo ""
echo "工程已就绪：$(pwd)/CoolBoat.xcodeproj"
echo "在 Xcode 中选 CoolBoat 目标 → Signing & Capabilities 选择你的 Team → 真机运行。"
echo "Bundle ID：com.kindledrop.coolboat（分享扩展：com.kindledrop.coolboat.share）"
echo "App Group：group.com.kindledrop.coolboat"

if command -v open >/dev/null 2>&1; then
  open CoolBoat.xcodeproj
fi
