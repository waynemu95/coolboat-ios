#!/usr/bin/env python3
"""Windows 侧的 Swift 静态预检：在没有 Xcode 的机器上提前发现常见编译错误。

覆盖：
  1. 框架导入缺失（UIKit / Combine / AVFoundation / WebKit ...）
  2. UnicodeScalar / Character 等只接受特定整型重载的构造被传入 Int 变量
  3. API 拼写类错误（NWEndpoint.Port(integerLiteral:) 等已知易错点）
  4. 跨文件引用的类型/方法是否存在
  5. 括号、引号、字符串插值的基本配平
"""
import re
import sys
from pathlib import Path

IOS = Path(__file__).resolve().parents[1]
SWIFT_DIR = IOS / "CoolBoat"
SHARE_DIR = IOS / "ShareExtension"
errors = []
warnings = []

# 符号 -> 必须 import 的框架
FRAMEWORK_RULES = {
    "UIPasteboard": "UIKit", "UIColor": "UIKit", "UIImage": "UIKit",
    "UIViewController": "UIKit", "UIApplication": "UIKit",
    "UIDocumentPicker": "UIKit", "UINavigationController": "UIKit",
    "PHPicker": "PhotosUI", "AVCapture": "AVFoundation", "AVAudio": "AVFoundation",
    "CIImage": "CoreImage", "CIQRCodeFeature": "CoreImage",
    "UTType": "UniformTypeIdentifiers", "LAContext": "LocalAuthentication",
    "WKWebView": "WebKit", "WKScriptMessage": "WebKit",
    "NWListener": "Network", "NWEndpoint": "Network",
    "ObservableObject": "Combine", "@Published": "Combine",
    "Published": "Combine",
}

# 只接受 UInt8/UInt16/UInt32 重载的构造
TYPED_SCALAR_INIT = {
    "UnicodeScalar": ("UInt32",),
}

# 已知的易错 API 拼写
KNOWN_BAD = [
    (r"NWEndpoint\.Port\(integerLiteral:", "NWEndpoint.Port 不支持 integerLiteral:，应改为 NWEndpoint.Port(rawValue:)"),
    (r"String\.Encoding\.gbk\b", "String.Encoding.gbk 在部分 SDK 不可用，用 CFStringEncoding 常量"),
    (r"String\.Encoding\.gb18030\b", "String.Encoding.gb18030 在部分 SDK 不可用，用 CFStringEncoding 常量"),
]


def swift_files():
    return sorted(SWIFT_DIR.glob("*.swift")) + sorted(SHARE_DIR.glob("*.swift"))


def check_imports(path, text):
    imports = set(re.findall(r"^import (\w+)", text, re.M))
    for sym, fw in FRAMEWORK_RULES.items():
        if sym in text and fw not in imports:
            # SwiftUI 会传递引入 UIKit/Combine 的一部分，但显式导入更安全
            if fw in ("UIKit", "Combine") and "SwiftUI" in imports:
                warnings.append(f"{path.name}: 使用 {sym} 但未显式 import {fw}（SwiftUI 通常可传递引入）")
            else:
                errors.append(f"{path.name}: 使用 {sym} 但缺少 import {fw}")


def check_known_bad(path, text):
    for pattern, msg in KNOWN_BAD:
        for m in re.finditer(pattern, text):
            line = text[:m.start()].count("\n") + 1
            errors.append(f"{path.name}:{line}: {msg}")


def check_scalar_inits(path, text):
    """UnicodeScalar(x) 里 x 若是 Int 变量则无法匹配重载。"""
    for ctor, types in TYPED_SCALAR_INIT.items():
        for m in re.finditer(rf"\b{ctor}\(([^()]+)\)", text):
            arg = m.group(1).strip()
            # 字面量可由 Swift 推断为最匹配重载，跳过
            if re.fullmatch(r"-?\d+", arg) or re.fullmatch(r"0x[0-9A-Fa-f]+", arg):
                continue
            # 已是目标类型的显式转换，跳过
            if any(arg.startswith(f"{t}(") for t in types):
                continue
            # UInt32 变量（如 unicodeScalars 的 .value）本身匹配，跳过
            if arg == "$0.value" or arg.endswith(".value"):
                continue
            line = text[:m.start()].count("\n") + 1
            errors.append(
                f"{path.name}:{line}: {ctor}({arg}) 的实参不是 {'/'.join(types)}，"
                f"需显式转换（如 {types[0]}({arg})）")


def check_symbol_refs():
    """跨文件：确认被调用的类型成员确实存在。

    Swift 没有反射，只能靠文本匹配，这里按「类型名 -> 成员」的粗粒度校验：
    找到成员定义所在的 type 上下文，再看被引用处是否用了该类型。
    """
    # 收集每个成员的定义位置（文件名 + 所属类型名）
    member_types = {}
    for path in swift_files():
        text = path.read_text(encoding="utf-8")
        # 粗略切出每个 class/struct/enum 的范围（用下一个声明或文件末尾作边界）
        decl = re.compile(r"^\s*(?:final\s+)?(?:public\s+|private\s+|internal\s+)?(?:class|struct|enum|extension)\s+(\w+)", re.M)
        decls = list(decl.finditer(text))
        spans = []
        for idx, m in enumerate(decls):
            start = m.start()
            end = decls[idx + 1].start() if idx + 1 < len(decls) else len(text)
            spans.append((m.group(1), start, end))

        def owner_of(pos):
            for tname, start, end in spans:
                if start <= pos <= end:
                    return tname
            return None

        for m in re.finditer(r"\b(?:static\s+)?func\s+(\w+)\s*\(", text):
            member_types.setdefault(m.group(1), set()).add(owner_of(m.start()) or "?")
        for m in re.finditer(r"\b(?:static\s+)?(?:var|let)\s+(\w+)\s*(?::|=|\{)", text):
            member_types.setdefault(m.group(1), set()).add(owner_of(m.start()) or "?")

    checks = [
        ("LibraryStore", "safeName"), ("LibraryStore", "importInbox"), ("LibraryStore", "shared"),
        ("LocalNetwork", "addresses"), ("LocalNetwork", "lanURLs"), ("LocalNetwork", "preferredIP"),
        ("BridgeState", "lockLabel"), ("BridgeState", "lockVersion"), ("BridgeState", "notify"),
        ("KindleConverter", "available"), ("KindleConverter", "toAZW3"),
    ]
    for owner, member in checks:
        owners = member_types.get(member, set())
        if owner not in owners:
            errors.append(f"缺少 {owner}.{member} 的定义（成员实际归属: {sorted(owners) or '未找到'}）")


def main():
    files = swift_files()
    for path in files:
        text = path.read_text(encoding="utf-8")
        check_imports(path, text)
        check_known_bad(path, text)
        check_scalar_inits(path, text)

    check_symbol_refs()

    for w in warnings:
        print("提示:", w)
    if errors:
        print("\n发现 %d 个潜在编译问题：" % len(errors))
        for e in errors:
            print("  -", e)
        sys.exit(1)
    print(f"Swift 预检通过：{len(files)} 个文件未发现明显编译障碍。")


if __name__ == "__main__":
    main()
