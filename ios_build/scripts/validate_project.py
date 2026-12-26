#!/usr/bin/env python3
"""Windows 侧静态校验：工程对象引用、文件清单、Swift 括号配平、资源可解码。"""
import base64
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

IOS = Path(__file__).resolve().parents[1]
ROOT = IOS.parent
errors = []
warnings = []


def check(ok, message):
    if not ok:
        errors.append(message)


def validate_pbxproj():
    path = IOS / "CoolBoat.xcodeproj" / "project.pbxproj"
    text = path.read_text(encoding="utf-8")
    ids = re.findall(r"^\s*([A-F0-9]{24})\b", text, re.M)
    dup = {i for i in ids if ids.count(i) > 1 and not re.search(rf"{i} /\* (Debug|Release) \*/", text)}
    # 同一 ID 在定义与引用处出现多次是正常的；只检查定义行是否重复。
    definitions = re.findall(r"^\s*([A-F0-9]{24}) /\* .*? \*/ = \{", text, re.M)
    dupdef = {i for i in definitions if definitions.count(i) > 1}
    if dupdef:
        errors.append(f"pbxproj 重复定义的对象 ID: {sorted(dupdef)}")
    for ref in re.findall(r"fileRef = ([A-F0-9]{24})", text):
        if ref not in ids:
            errors.append(f"pbxproj 引用了不存在的 fileRef: {ref}")
    for key in ("A10000000000000000000100 /* CoolBoat */", "A10000000000000000000400 /* CoolBoatShare */"):
        if key not in text:
            errors.append(f"pbxproj 缺少目标: {key}")
    if "A100000000000000000003A0 /* CoolBoatShare.appex in Embed App Extensions */" not in text:
        errors.append("pbxproj 没有把分享扩展嵌入主 App")
    for key in ("A10000000000000000000640 /* XCRemoteSwiftPackageReference \"swift-nio-ssh\" */",
                "A10000000000000000000650 /* NIOSSH */"):
        if key not in text:
            errors.append(f"pbxproj 缺少 SwiftPM 依赖对象: {key}")
    print(f"pbxproj: {len(set(ids))} 个对象，{len(definitions)} 个定义")


def validate_files():
    swift_dir = IOS / "CoolBoat"
    expected = ["CoolBoatApp.swift", "ContentView.swift", "HttpServer.swift",
                "LibraryStore.swift", "LocalNetwork.swift", "WebAssets.swift",
                "WebBridge.swift", "ScannerView.swift", "KindleConverter.swift",
                "DocToEpub.swift", "SshManager.swift", "kindleconv-bridge.h",
                "Info.plist", "CoolBoat.entitlements"]
    for name in expected:
        if not (swift_dir / name).is_file():
            errors.append(f"缺少文件: CoolBoat/{name}")
    for name in ["ShareViewController.swift", "Info.plist", "ShareExtension.entitlements"]:
        if not (IOS / "ShareExtension" / name).is_file():
            errors.append(f"缺少文件: ShareExtension/{name}")
    icon = swift_dir / "Assets.xcassets/AppIcon.appiconset/Icon-1024.png"
    if icon.is_file():
        import struct
        with icon.open("rb") as f:
            f.read(16)
            w, h, depth, color = struct.unpack(">IIBB", f.read(10))
        if (w, h, depth, color) != (1024, 1024, 8, 2):
            errors.append(f"AppIcon 格式不正确: {w}x{h} depth={depth} color={color}")
    else:
        errors.append("缺少 AppIcon")


def brace_balance(text, label):
    stack = []
    i = 0
    state = "code"
    while i < len(text):
        c = text[i]
        nxt = text[i + 1] if i + 1 < len(text) else ""
        if state == "code":
            if c == "/" and nxt == "/":
                state = "line"; i += 2; continue
            if c == "/" and nxt == "*":
                state = "block"; i += 2; continue
            if text.startswith('"""', i):
                state = "multi"; i += 3; continue
            if c == '"':
                state = "string"; i += 1; continue
            if c == "{" or c == "(" or c == "[":
                stack.append((c, i))
            elif c in "})]":
                if not stack:
                    errors.append(f"{label}: 第 {text[:i].count(chr(10)) + 1} 行多余的 {c}")
                    return
                opening = stack.pop()[0]
                if "({[".index(opening) != ")}]".index(c):
                    errors.append(f"{label}: 第 {text[:i].count(chr(10)) + 1} 行括号不匹配 {opening}{c}")
                    return
        elif state == "line":
            if c == "\n": state = "code"
        elif state == "block":
            if c == "*" and nxt == "/":
                state = "code"; i += 2; continue
        elif state == "string":
            if c == "\\":
                i += 2; continue
            if c == '"': state = "code"
        elif state == "multi":
            if text.startswith('"""', i):
                state = "code"; i += 3; continue
        i += 1
    if stack:
        line = text[:stack[-1][1]].count("\n") + 1
        errors.append(f"{label}: 未闭合的 {stack[-1][0]}（第 {line} 行），共 {len(stack)} 个")


def validate_swift():
    for path in sorted((IOS / "CoolBoat").glob("*.swift")) + sorted((IOS / "ShareExtension").glob("*.swift")):
        brace_balance(path.read_text(encoding="utf-8"), path.name)
    print(f"Swift: 校验了 {len(list((IOS / 'CoolBoat').glob('*.swift'))) + 1} 个文件")


def validate_plist():
    for path in [IOS / "CoolBoat/Info.plist", IOS / "ShareExtension/Info.plist",
                 IOS / "CoolBoat/CoolBoat.entitlements", IOS / "ShareExtension/ShareExtension.entitlements"]:
        try:
            ET.parse(path)
        except Exception as e:
            errors.append(f"{path.name} XML 解析失败: {e}")
    info = (IOS / "CoolBoat/Info.plist").read_text(encoding="utf-8")
    for key in ["NSLocalNetworkUsageDescription", "NSCameraUsageDescription",
                "NSPhotoLibraryUsageDescription", "NSFaceIDUsageDescription", "NSAllowsLocalNetworking"]:
        if key not in info:
            errors.append(f"Info.plist 缺少 {key}")


def validate_assets():
    text = (IOS / "CoolBoat/WebAssets.swift").read_text(encoding="utf-8")
    for name in ["management", "send", "qr", "qrJS", "qrgenJS", "kindleQRHTML", "iconSVG", "sshHTML"]:
        m = re.search(rf"static let {name} = decoded\((.*?)\n    \)", text, re.S)
        if not m:
            errors.append(f"WebAssets.swift 缺少 {name}")
            continue
        parts = re.findall(r'"([A-Za-z0-9+/=]+)"', m.group(1))
        try:
            decoded = base64.b64decode("".join(parts)).decode("utf-8")
        except Exception as e:
            errors.append(f"{name} base64 解码失败: {e}")
            continue
        if len(decoded) < 20:
            errors.append(f"{name} 解码后内容过短")
        print(f"WebAssets.{name}: {len(decoded)} 字符")


def validate_routes():
    server = (ROOT / "server.py").read_text(encoding="utf-8")
    swift = (IOS / "CoolBoat/HttpServer.swift").read_text(encoding="utf-8")
    for route in ["/api/upload", "/api/list", "/api/info", "/api/delete", "/api/rename",
                  "/api/convert", "/api/fetch", "/api/settings", "/api/backup",
                  "/kindle", "/send", "/ssh", "/qr", "/qr.js", "/qrgen.js", "/d/"]:
        if route not in swift:
            errors.append(f"Swift 服务缺少路由 {route}")
        if route not in server:
            warnings.append(f"电脑版没有路由 {route}（可忽略）")


def validate_converter():
    conv = IOS / "native/converter"
    for name in ["Cargo.toml", "Cargo.lock", "src/lib.rs", "include/kindleconv.h"]:
        if not (conv / name).is_file():
            errors.append(f"缺少转换引擎文件: native/converter/{name}")
    rs = (conv / "src/lib.rs").read_text(encoding="utf-8") if (conv / "src/lib.rs").is_file() else ""
    for symbol in ["kindleconv_convert_file", "kindleconv_last_error", "kindleconv_version",
                   "kindling::epub::extract_epub", "kindling::mobi::build_mobi"]:
        if symbol not in rs:
            errors.append(f"转换引擎源码缺少 {symbol}")
    hdr = (conv / "include/kindleconv.h").read_text(encoding="utf-8") if (conv / "include/kindleconv.h").is_file() else ""
    for symbol in ["kindleconv_convert_file", "kindleconv_last_error", "kindleconv_version"]:
        if symbol not in hdr:
            errors.append(f"kindleconv.h 缺少声明 {symbol}")
    bridge = (IOS / "CoolBoat/kindleconv-bridge.h")
    if bridge.is_file():
        b = bridge.read_text(encoding="utf-8")
        if "__attribute__((weak))" not in b:
            warnings.append("桥接头未使用 weak 链接，未编译静态库时可能链接失败")
    build_conv = IOS / "build_converter.sh"
    if not build_conv.is_file():
        errors.append("缺少 build_converter.sh")
    print("转换引擎: C ABI 源码与头文件就位")


def validate_xcframework():
    xcf = IOS / "CoolBoat/Frameworks/KindleConv.xcframework"
    plist = xcf / "Info.plist"
    if not plist.is_file():
        warnings.append("未找到预编译 KindleConv.xcframework（转换功能需在 Mac 用 build_converter.sh 编译）")
        return
    import plistlib
    try:
        data = plistlib.loads(plist.read_bytes())
    except Exception as e:
        errors.append(f"XCFramework Info.plist 解析失败: {e}")
        return
    libs = data.get("Libraries", [])
    if len(libs) != 2:
        errors.append(f"XCFramework 应包含 device + simulator 两个库，实际 {len(libs)}")
    for lib in libs:
        ident = lib.get("LibraryIdentifier", "?")
        base = xcf / ident
        binary = base / lib.get("LibraryPath", "libkindleconv.a")
        if not binary.is_file():
            errors.append(f"XCFramework 缺少库文件: {ident}/{binary.name}")
        elif binary.stat().st_size < 1000000:
            errors.append(f"XCFramework 库文件过小，可能编译不完整: {ident}")
        header = base / lib.get("HeadersPath", "Headers") / "kindleconv.h"
        if not header.is_file():
            errors.append(f"XCFramework 缺少头文件: {ident}/Headers/kindleconv.h")
        # 校验三个 C ABI 符号确实编入库中
        blob = binary.read_bytes()
        for sym in (b"kindleconv_convert_file", b"kindleconv_last_error", b"kindleconv_version"):
            if sym not in blob:
                errors.append(f"XCFramework {ident} 缺少符号 {sym.decode()}")
    # simulator 应为 fat (magic 0xCAFEBABE)
    sim = xcf / "ios-arm64_x86_64-simulator/libkindleconv.a"
    if sim.is_file() and sim.read_bytes()[:4] != b"\xca\xfe\xba\xbe":
        errors.append("XCFramework simulator 库不是 arm64+x86_64 fat 格式")
    print("XCFramework: device + simulator(fat arm64/x86_64) 完整，C ABI 符号齐全")


def validate_swift_lint():
    """调用 swift_lint.py 提前发现框架导入缺失等编译障碍。"""
    import subprocess
    lint = IOS / "scripts" / "swift_lint.py"
    if not lint.is_file():
        errors.append("缺少 scripts/swift_lint.py")
        return
    try:
        r = subprocess.run([sys.executable, str(lint)], capture_output=True, text=True,
                           encoding="utf-8", errors="replace")
    except Exception as e:
        warnings.append(f"Swift 预检未能运行: {e}")
        return
    if r.returncode != 0:
        errors.append("Swift 预检发现问题:" + chr(10) + (r.stdout or "").strip())
    else:
        print((r.stdout or "").strip())


def validate_scheme():
    """xcodebuild -scheme 需要共享 scheme，缺失会导致 CI 无法构建。"""
    scheme = IOS / "CoolBoat.xcodeproj/xcshareddata/xcschemes/CoolBoat.xcscheme"
    if not scheme.is_file():
        errors.append("缺少共享 scheme（xcodebuild -scheme 会失败）")
        return
    text = scheme.read_text(encoding="utf-8")
    for target in ("A10000000000000000000100", "A10000000000000000000400"):
        if target not in text:
            errors.append(f"scheme 未引用 target {target}")
    try:
        ET.fromstring(text)
    except Exception as e:
        errors.append(f"scheme XML 解析失败: {e}")
    print("Scheme: CoolBoat.xcscheme 就位")


def validate_workflow():
    """检查 GitHub Actions 配置存在且包含关键步骤。"""
    wf = ROOT / ".github" / "workflows" / "ios-ipa.yml"
    if not wf.is_file():
        warnings.append("缺少 .github/workflows/ios-ipa.yml（无 Mac 时的云端编译入口）")
        return
    text = wf.read_text(encoding="utf-8")
    for key in ("runs-on: macos", "xcodebuild build", "upload-artifact",
                "CoolBoat-unsigned.ipa", "CoolBoat-signed.ipa", "working-directory: ios_build"):
        if key not in text:
            errors.append(f"workflow 缺少关键内容: {key}")
    print("Workflow: ios-ipa.yml 就位（云端 macOS 编译，可选正式签名）")


def validate_package_resolved():
    """SwiftPM 版本锁定文件，避免 CI 拉到要求更高 Xcode 的新版依赖。"""
    import json
    path = IOS / "CoolBoat.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    if not path.is_file():
        errors.append("缺少 Package.resolved（SwiftPM 依赖版本未锁定）")
        return
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        pins = {p["identity"]: p["state"]["version"] for p in data.get("pins", [])}
    except Exception as e:
        errors.append(f"Package.resolved 解析失败: {e}")
        return
    expected = {"swift-nio-ssh": "0.10.0", "swift-nio": "2.81.0",
                "swift-crypto": "3.10.0", "swift-atomics": "1.2.0"}
    for name, ver in expected.items():
        if pins.get(name) != ver:
            errors.append(f"Package.resolved 缺少或版本不符: {name} 应为 {ver}，实际 {pins.get(name)}")
    print(f"SwiftPM: 锁定 {len(pins)} 个依赖版本")


def main():
    validate_pbxproj()
    validate_package_resolved()
    validate_files()
    validate_swift()
    validate_plist()
    validate_assets()
    validate_routes()
    validate_converter()
    validate_xcframework()
    validate_swift_lint()
    validate_scheme()
    validate_workflow()
    for w in warnings:
        print("提示:", w)
    if errors:
        print("\n发现 %d 个问题：" % len(errors))
        for e in errors:
            print("  -", e)
        sys.exit(1)
    print("\n全部静态检查通过。")


if __name__ == "__main__":
    main()
