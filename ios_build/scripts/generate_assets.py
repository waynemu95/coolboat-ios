#!/usr/bin/env python3
"""从电脑版 server.py 抽取网页模板与离线二维码库，生成 iOS 用的 WebAssets.swift。"""
import base64
import importlib.util
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUT = Path(__file__).resolve().parents[1] / "CoolBoat" / "WebAssets.swift"


def load_server_module():
    spec = importlib.util.spec_from_file_location("coolboat_server", ROOT / "server.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def swift_base64(text: str, indent: str = "        ") -> str:
    encoded = base64.b64encode(text.encode("utf-8")).decode("ascii")
    chunks = [encoded[i:i + 1800] for i in range(0, len(encoded), 1800)]
    return (" +\n" + indent).join(f'"{c}"' for c in chunks)


TEMPLATE = '''// 自动生成，请勿手改。运行 ios_build/scripts/generate_assets.py 重新生成。
import Foundation

enum WebAssets {{
    private static func decoded(_ encoded: String) -> String {{
        guard let data = Data(base64Encoded: encoded),
              let text = String(data: data, encoding: .utf8) else {{ return "" }}
        return text
    }}

    static let management = decoded(
{management}
    )

    static let send = decoded(
{send}
    )

    static let qr = decoded(
{qr}
    )

    static let qrJS = decoded(
{qrjs}
    )

    static let qrgenJS = decoded(
{qrgen}
    )

    static let kindleQRHTML = decoded(
{kindleqr}
    )

    static let iconSVG = decoded(
{icon}
    )

    static let sshHTML = decoded(
{ssh}
    )

    static func kindle(items: [[String: Any]], showAll: Bool) -> String {{
        let ready: Set<String> = ["azw3", "azw", "mobi", "prc", "pdf", "txt", "kfx"]
        var rows: [String] = []
        var shown = 0
        var hidden = 0
        for item in items {{
            guard let name = item["name"] as? String,
                  let id = item["id"] as? String,
                  let ext = (item["ext"] as? String)?.lowercased() else {{ continue }}
            if !showAll && !ready.contains(ext) {{ hidden += 1; continue }}
            shown += 1
            let size = (item["size"] as? NSNumber)?.int64Value ?? 0
            let badge = ready.contains(ext) ? "" : " <small>(设备可能无法打开)</small>"
            rows.append("<li><a href=\\"/d/\\(WebAssets.esc(id))\\">\\(WebAssets.esc(name))</a>"
                + "<span class=\\"sz\\">\\(WebAssets.sizeText(size))\\(badge)</span></li>")
        }}
        if rows.isEmpty {{ rows.append("<li class=\\"empty\\">书架是空的。请在手机上上传文件。</li>") }}
        let allLink = (!showAll && hidden > 0)
            ? "<p><a href=\\"/kindle?all=1\\">显示全部 \\(hidden) 个文件（含 EPUB 等）</a></p>" : ""
        return """
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Kindle 书架</title>
<style>
body {{ font-family: sans-serif; margin: 0; padding: 16px; background: #fff; color: #000; }}
h1 {{ font-size: 24px; margin: 0 0 6px; }}
p {{ font-size: 14px; color: #444; margin: 0 0 16px; }}
ul {{ list-style: none; padding: 0; margin: 0; }}
li {{ border-bottom: 1px solid #ddd; padding: 12px 0; font-size: 18px; }}
a {{ color: #000; text-decoration: none; font-weight: bold; }}
.sz {{ display: block; font-size: 13px; color: #666; margin-top: 4px; font-weight: normal; }}
.empty {{ color: #777; }}
.qrpanel {{ text-align:center; border:1px solid #ddd; padding:20px; margin:0 0 18px; }}
.qrpanel h2 {{ font-size:18px; margin:0 0 10px; }}
.qrpanel table {{ margin:0 auto; border-collapse:collapse; }}
.qrpanel td {{ padding:0; }}
.qrhint {{ font-size:13px !important; color:#555 !important; margin:10px 0 !important; }}
.qrpanel a {{ font-size:15px; }}
</style>
</head>
<body>
<h1>Kindle 书架</h1>
\\(kindleQRHTML)
<p>共 \\(shown) 个文件 · 点击书名下载</p>
<ul>\\(rows.joined())</ul>
\\(allLink)
</body>
</html>"""
    }}

    static func esc(_ value: String) -> String {{
        var out = ""
        for ch in value {{
            switch ch {{
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.append(ch)
            }}
        }}
        return out
    }}

    static func sizeText(_ bytes: Int64) -> String {{
        if bytes < 1024 {{ return "\\(bytes) B" }}
        if bytes < 1048576 {{ return String(format: "%.1f KB", Double(bytes) / 1024) }}
        if bytes < 1073741824 {{ return String(format: "%.1f MB", Double(bytes) / 1048576) }}
        return String(format: "%.2f GB", Double(bytes) / 1073741824)
    }}
}}
'''


def iosify(html: str, management: bool = False) -> str:
    """把电脑版页面改成适合 iPhone 使用：本机选书按钮、不同的转换说明。"""
    html = html.replace('<a href="/webclip" style="color:var(--accent);font-weight:600;text-decoration:none;margin-left:8px">iPhone 添加到主屏幕 →</a>', "")
    html = html.replace("在这台电脑上上传", "在这台手机上上传")
    html = html.replace("Kindle 连上与此电脑相同的 Wi-Fi", "Kindle 连上与此手机相同的 Wi-Fi")
    html = html.replace("关闭窗口不影响服务运行，按 Ctrl+C 停止", "App 保持在前台（或允许后台音频）即可持续服务")
    html = html.replace(
        "已检测到 Calibre：EPUB / TXT / DOCX 等可以一键转换成 Kindle 可读的 AZW3。",
        "本机转换已就绪：EPUB / TXT / Word / RTF / HTML / FB2 / ODT 都能一键转成 Kindle 可读的 AZW3。")
    html = html.replace(
        "未检测到 Calibre。EPUB 无法被 Kindle 直接打开；安装 Calibre 后刷新此页，即可一键转换成 AZW3。",
        "转换引擎未安装：在 Mac 上运行 build_converter.sh 编译 Kindling 引擎后重新打包，即可一键转 AZW3。PDF / MOBI / AZW3 可直接阅读。")
    pick_button = ('<button class="btn" onclick="window.CoolBoat && window.CoolBoat.pickFiles()">'
                   '从 iPhone 文件选书</button>')
    if management:
        html = html.replace('<button class="btn primary" id="upload" disabled>上传到书库</button>',
                            '<button class="btn primary" id="upload" disabled>上传到书库</button>' + pick_button)
    else:
        html = html.replace('<button class="btn" id="upload" disabled>发送到书库</button>',
                            '<button class="btn" id="upload" disabled>发送到书库</button>' + pick_button)
    return html


def main():
    srv = load_server_module()
    icon = srv.ICON_SVG.decode("utf-8")
    rendered = TEMPLATE.format(
        management=swift_base64(iosify(srv.MANAGEMENT_HTML, management=True)),
        send=swift_base64(iosify(srv.SEND_HTML)),
        qr=swift_base64(srv.QR_HTML),
        qrjs=swift_base64(srv.QR_LIB_JS),
        qrgen=swift_base64(srv.QRGEN_LIB_JS),
        kindleqr=swift_base64(srv.KINDLE_QR_HTML),
        icon=swift_base64(icon),
        ssh=swift_base64(srv.SSH_HTML),
    )
    OUT.write_text(rendered, encoding="utf-8")
    print(f"已生成 {OUT}（{OUT.stat().st_size} 字节）")


if __name__ == "__main__":
    main()
