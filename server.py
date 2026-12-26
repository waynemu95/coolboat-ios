#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Kindle 局域网投书站 —— 零依赖单文件服务

电脑上打开管理页上传电子书，Kindle 用「实验性浏览器」访问 /kindle 直接下载。
全程走局域网，不上传云端，不需要账号。

用法：
    python server.py                       # 默认 0.0.0.0:80（被占用自动退回 8080）
    python server.py --port 9000 --open    # 换端口并自动打开管理页
    python server.py --password 123456     # 给管理页加一层 Basic 口令保护
    python server.py --library D:/books    # 自定义书库目录

可选：安装 Calibre 后可一键把 EPUB/TXT/DOCX 等转成 Kindle 可读的 AZW3。
"""

from __future__ import annotations

import argparse
import base64
import hmac
import html
import io
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
import unicodedata
import urllib.parse
import urllib.request
import uuid
import webbrowser
import zipfile
from email import policy
from email.message import Message
from email.parser import BytesParser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

VERSION = "1.6"

# iPhone「添加到主屏幕」用的 Web Clip 页面与图标，和本文件放在一起即可
WEBCLIP_HTML = (Path(__file__).with_name("webclip.html")).read_text(encoding="utf-8") \
    if (Path(__file__).with_name("webclip.html")).is_file() else ""
WEBCLIP_ICON = (Path(__file__).with_name("webclip-icon.png")).read_bytes() \
    if (Path(__file__).with_name("webclip-icon.png")).is_file() else b""
# 第二个模块：SSH 连接页面（App 内 WebView 加载，通过 CoolBoat JS 桥调用原生 SSH）
SSH_HTML = (Path(__file__).with_name("ssh_page.html")).read_text(encoding="utf-8") \
    if (Path(__file__).with_name("ssh_page.html")).is_file() else ""

# Kindle 实验性浏览器下载后能直接打开的格式
KINDLE_EXTS = {"azw3", "azw", "mobi", "prc", "pdf", "txt", "kfx"}
# 可以借助 Calibre 转成 AZW3 的格式
CONVERTIBLE_EXTS = {"epub", "txt", "docx", "doc", "rtf", "html", "htm", "fb2", "odt", "mobi"}
MAX_REQUEST = 1024 * 1024 * 1024  # 单次请求上限 1GB


# ---------------------------------------------------------------- 工具函数

def lan_ips() -> list[str]:
    """尽量找出本机在局域网中的 IPv4 地址"""
    found: set[str] = set()
    s = None
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("223.5.5.5", 80))
        found.add(s.getsockname()[0])
    except Exception:
        pass
    finally:
        if s is not None:
            s.close()
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = info[4][0]
            if not ip.startswith("127."):
                found.add(ip)
    except Exception:
        pass
    return sorted(found)


def safe_filename(name: str) -> str:
    name = unicodedata.normalize("NFKC", name).replace("\\", "/").split("/")[-1]
    name = re.sub(r'[\x00-\x1f<>:"|?*]', "_", name).strip(" .")
    return name[:180] or "untitled"


def human_size(num: int) -> str:
    for unit in ("B", "KB", "MB", "GB"):
        if num < 1024 or unit == "GB":
            return f"{num:.0f} {unit}" if unit == "B" else f"{num:.1f} {unit}"
        num /= 1024
    return f"{num:.1f} GB"


def find_calibre() -> str | None:
    exe = shutil.which("ebook-convert")
    if exe:
        return exe
    candidates = [
        Path(os.environ.get("ProgramFiles", "")) / "Calibre2" / "ebook-convert.exe",
        Path(os.environ.get("ProgramFiles(x86)", "")) / "Calibre2" / "ebook-convert.exe",
        Path.home() / "AppData" / "Local" / "Programs" / "Calibre" / "ebook-convert.exe",
        Path("/usr/bin/ebook-convert"),
        Path("/usr/local/bin/ebook-convert"),
        Path("/Applications/calibre.app/Contents/MacOS/ebook-convert"),
    ]
    for c in candidates:
        if c.is_file():
            return str(c)
    return None


def parse_multipart(body: bytes, content_type: str) -> list[tuple[str, bytes]]:
    """用标准库 email 解析 multipart/form-data（Python 3.13 已移除 cgi 模块）"""
    header = Message()
    header["content-type"] = content_type
    boundary = header.get_param("boundary")
    if not boundary:
        raise ValueError("请求缺少 multipart boundary")
    blob = (
        "MIME-Version: 1.0\r\n"
        'Content-Type: multipart/form-data; boundary="' + boundary + '"\r\n\r\n'
    ).encode("ascii") + body
    msg = BytesParser(policy=policy.default).parsebytes(blob)
    result: list[tuple[str, bytes]] = []
    if msg.is_multipart():
        for part in msg.iter_parts():
            if part.get_content_disposition() != "form-data":
                continue
            filename = part.get_filename()
            data = part.get_payload(decode=True)
            if filename and data is not None:
                result.append((safe_filename(filename), data))
    return result


# ---------------------------------------------------------------- 书库

class Library:
    def __init__(self, root: Path):
        self.root = root
        self.root.mkdir(parents=True, exist_ok=True)
        self.index_file = self.root / "library.json"
        self.lock = threading.RLock()
        self.items: list[dict] = []
        self._load()

    def _load(self) -> None:
        try:
            data = json.loads(self.index_file.read_text(encoding="utf-8"))
            if isinstance(data, list):
                self.items = data
        except Exception:
            self.items = []

    def _save(self) -> None:
        tmp = self.root / "library.json.tmp"
        tmp.write_text(json.dumps(self.items, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(tmp, self.index_file)

    def list(self) -> list[dict]:
        with self.lock:
            return sorted(self.items, key=lambda x: x.get("ts", 0), reverse=True)

    def get(self, item_id: str) -> dict | None:
        with self.lock:
            return next((i for i in self.items if i["id"] == item_id), None)

    def add(self, data: bytes, original_name: str) -> dict:
        return self.add_stream(io.BytesIO(data), original_name)

    def add_stream(self, stream, original_name: str) -> dict:
        """从流写入书库，避免额外持有整份文件副本"""
        name = safe_filename(original_name)
        ext = Path(name).suffix.lower().lstrip(".") or "bin"
        with self.lock:
            item = {
                "id": uuid.uuid4().hex,
                "name": name,
                "ext": ext,
                "size": 0,
                "added": time.strftime("%Y-%m-%d %H:%M"),
                "ts": time.time(),
                "stored": "",
                "source": None,
                "converted_to": None,
            }
            item["stored"] = item["id"] + "." + ext
            target = self.root / item["stored"]
            with target.open("wb") as out:
                shutil.copyfileobj(stream, out, 1024 * 1024)
            item["size"] = target.stat().st_size
            self.items.insert(0, item)
            self._save()
            return item

    def rename(self, item_id: str, new_name: str) -> dict:
        name = safe_filename(new_name)
        if name == "untitled":
            raise ValueError("请输入有效的文件名")
        with self.lock:
            item = self.get(item_id)
            if item is None:
                raise ValueError("文件不存在")
            item["name"] = name
            item["ext"] = Path(name).suffix.lower().lstrip(".") or "bin"
            self._save()
            return item

    def delete(self, item_id: str) -> bool:
        with self.lock:
            item = self.get(item_id)
            if item is None:
                return False
            self.items = [i for i in self.items if i["id"] != item_id]
            self._save()
        try:
            (self.root / item["stored"]).unlink()
        except OSError:
            pass
        return True

    def convert(self, item_id: str, calibre: str) -> dict:
        src = self.get(item_id)
        if src is None:
            raise ValueError("文件不存在")
        ext = src["ext"].lower()
        if ext == "azw3":
            raise ValueError("这个文件已经是 AZW3 格式")
        if ext not in CONVERTIBLE_EXTS:
            raise ValueError(f".{ext} 暂不支持自动转换")
        out_file = self.root / (uuid.uuid4().hex + ".azw3")
        cmd = [calibre, str(self.root / src["stored"]), str(out_file), "--output-profile=kindle"]
        try:
            proc = subprocess.run(cmd, capture_output=True, timeout=300)
        except subprocess.TimeoutExpired as exc:
            raise RuntimeError("转换超时（超过 5 分钟）") from exc
        if proc.returncode != 0 or not out_file.is_file():
            detail = (proc.stderr or proc.stdout or b"").decode("utf-8", "replace").strip()
            raise RuntimeError(detail[-400:] or "Calibre 转换失败")
        with self.lock:
            item = {
                "id": uuid.uuid4().hex,
                "name": Path(src["name"]).stem + ".azw3",
                "ext": "azw3",
                "size": out_file.stat().st_size,
                "added": time.strftime("%Y-%m-%d %H:%M"),
                "ts": time.time(),
                "stored": out_file.name,
                "source": src["id"],
                "converted_to": None,
            }
            src["converted_to"] = item["id"]
            self.items.insert(0, item)
            self._save()
        return item


# ---------------------------------------------------------------- Kindle 端页面

def render_kindle_page(items: list[dict], show_all: bool) -> str:
    rows = []
    shown = 0
    hidden = 0
    for item in items:
        ext = item["ext"].lower()
        if not show_all and ext not in KINDLE_EXTS:
            hidden += 1
            continue
        shown += 1
        badge = "" if ext in KINDLE_EXTS else " <small>(设备可能无法打开)</small>"
        rows.append(
            f'<li><a href="/d/{item["id"]}">{html.escape(item["name"])}</a>'
            f'<span class="sz">{human_size(item["size"])}{badge}</span></li>'
        )
    if not rows:
        rows.append('<li class="empty">书架是空的。请在电脑上上传文件。</li>')
    all_link = (
        f'<p><a href="/kindle?all=1">显示全部 {hidden} 个文件（含 EPUB 等）</a></p>'
        if hidden and not show_all else ""
    )
    return f"""<!doctype html>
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
{KINDLE_QR_HTML}
<p>共 {shown} 个文件 · 点击书名下载</p>
<ul>{''.join(rows)}</ul>
{all_link}
</body>
</html>"""


# ---------------------------------------------------------------- 管理端页面

MANAGEMENT_HTML = r"""<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Kindle 投书站</title>
<style>
:root {
  --bg: #f5f6f8; --card: #fff; --line: #e6e8ec; --text: #1c2230;
  --muted: #6b7280; --accent: #2f6df6; --danger: #d64545; --ok: #14865b;
}
* { box-sizing: border-box; }
body { margin:0; background:var(--bg); color:var(--text);
  font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", "Microsoft YaHei", sans-serif;
  font-size:14px; line-height:1.5; }
.wrap { max-width:1080px; margin:0 auto; padding:36px 20px 70px; }
.hero { display:flex; justify-content:space-between; gap:24px; align-items:flex-start; margin-bottom:26px; flex-wrap:wrap; }
.eyebrow { font-size:11px; letter-spacing:.16em; color:var(--accent); font-weight:700; margin-bottom:8px; }
h1 { font-size:30px; margin:0 0 8px; letter-spacing:-.02em; }
.sub { margin:0; color:var(--muted); }
.addr-card { background:var(--card); border:1px solid var(--line); border-radius:14px; padding:14px 16px; min-width:310px;
  box-shadow:0 2px 10px rgba(20,30,60,.04); }
.addr-label { font-size:11px; color:var(--muted); margin-bottom:6px; }
.addr-row { display:flex; gap:8px; align-items:center; }
.addr { font-family:ui-monospace,Consolas,monospace; font-size:13px; font-weight:600; flex:1; min-width:0; }
select.addr { border:0; background:transparent; padding:3px 0; outline:none; color:var(--text); cursor:pointer; }
.addr-card a { display:inline-block; margin-top:10px; color:var(--accent); text-decoration:none; font-weight:600; font-size:13px; }
.grid { display:grid; grid-template-columns:1.15fr .85fr; gap:18px; margin-bottom:18px; }
.card { background:var(--card); border:1px solid var(--line); border-radius:16px; padding:22px;
  box-shadow:0 2px 12px rgba(20,30,60,.04); }
.card h2 { font-size:16px; margin:0 0 14px; }
.drop { border:2px dashed #cbd2e0; border-radius:12px; padding:32px 18px; text-align:center; color:var(--muted);
  transition:.15s; cursor:pointer; background:#fafbfe; }
.drop.over { border-color:var(--accent); background:#f0f5ff; color:var(--accent); }
.drop b { color:var(--text); }
.link { color:var(--accent); text-decoration:underline; cursor:pointer; }
.hint { font-size:12px; color:var(--muted); margin-top:10px; }
.chips { display:flex; flex-wrap:wrap; gap:8px; margin-top:14px; }
.chip { background:#eef2fb; border-radius:20px; padding:5px 11px; font-size:12px; }
.actions-top { display:flex; gap:10px; align-items:center; margin-top:16px; }
.btn { border:1px solid var(--line); background:#fff; color:var(--text); border-radius:9px;
  padding:7px 13px; font-size:13px; cursor:pointer; text-decoration:none; display:inline-block; line-height:1.4; }
.btn:hover { border-color:#b9c2d4; }
.btn.primary { background:var(--accent); border-color:var(--accent); color:#fff; }
.btn.primary:hover { filter:brightness(.95); }
.btn.danger { color:var(--danger); }
.btn:disabled { opacity:.45; cursor:not-allowed; }
.progress { height:6px; background:#e9edf5; border-radius:6px; overflow:hidden; margin-top:14px; display:none; }
.progress > i { display:block; height:100%; width:0; background:var(--accent); transition:width .1s; }
.steps { margin:0; padding-left:20px; color:var(--text); }
.steps li { margin-bottom:10px; }
.steps small { color:var(--muted); }
.note { margin-top:14px; padding:12px 14px; background:#fff8e8; border-radius:10px; font-size:12px; color:#7a5b16; }
.toolbar { display:flex; align-items:center; gap:10px; flex-wrap:wrap; margin-bottom:6px; }
.toolbar h2 { margin:0 auto 0 0; }
.filters { display:flex; gap:4px; background:#f1f3f7; border-radius:9px; padding:3px; }
.filters button { border:0; background:transparent; padding:5px 11px; border-radius:7px; cursor:pointer; font-size:12px; color:var(--muted); }
.filters button.active { background:#fff; color:var(--text); box-shadow:0 1px 3px rgba(0,0,0,.08); }
input.search { border:1px solid var(--line); border-radius:9px; padding:7px 11px; font-size:13px; width:160px; outline:none; }
input.search:focus { border-color:var(--accent); }
#list { margin-top:10px; }
.row { display:flex; gap:14px; align-items:center; padding:13px 2px; border-bottom:1px solid var(--line); }
.row:last-child { border-bottom:0; }
.badge { width:48px; flex:0 0 48px; text-align:center; font-size:10px; font-weight:700; padding:7px 0;
  border-radius:7px; background:#eef2fb; color:#4a5b7d; text-transform:uppercase; }
.badge.ready { background:#e7f6ef; color:var(--ok); }
.meta { flex:1; min-width:0; }
.name { font-weight:600; white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.meta .small { font-size:12px; color:var(--muted); }
.tag { font-size:11px; background:#fff2df; color:#98621a; padding:1px 6px; border-radius:5px; margin-left:6px; }
.row-actions { display:flex; gap:7px; flex-wrap:wrap; justify-content:flex-end; }
.empty-list { text-align:center; color:var(--muted); padding:34px 0; }
#toast { position:fixed; right:22px; bottom:22px; display:flex; flex-direction:column; gap:8px; z-index:99; }
.toast { background:#202838; color:#fff; padding:11px 16px; border-radius:10px; font-size:13px;
  box-shadow:0 8px 24px rgba(0,0,0,.18); max-width:360px; }
.toast.err { background:#a83232; }
footer { text-align:center; color:var(--muted); font-size:12px; margin-top:26px; }
.qr-layout { display:flex; gap:26px; align-items:center; flex-wrap:wrap; }
#qrbox { flex:0 0 auto; width:184px; height:184px; padding:4px; background:#fff;
  border:1px solid var(--line); border-radius:12px; }
#qrbox img, #qrbox canvas { width:176px !important; height:176px !important; }
.qr-fail { font-size:12px; color:var(--danger); padding:60px 10px; text-align:center; }
.qr-info { flex:1; min-width:240px; }
.qr-info p { margin:0 0 12px; }
.qr-url { font-family:ui-monospace,Consolas,monospace; font-size:13px; font-weight:600;
  background:#f1f4fb; border-radius:9px; padding:9px 12px; word-break:break-all; margin-bottom:12px; }
.qr-btns { display:flex; gap:9px; flex-wrap:wrap; }
.switch { display:flex; align-items:center; gap:6px; font-size:12px; color:var(--muted); white-space:nowrap; }
.switch input { accent-color:var(--accent); }
/* 顶部导航栏 */
.navbar { position:sticky; top:0; z-index:60; background:rgba(255,255,255,.93);
  -webkit-backdrop-filter:blur(12px); backdrop-filter:blur(12px);
  border-bottom:1px solid var(--line); }
.navbar-inner { max-width:1080px; margin:0 auto; height:58px; padding:0 20px;
  display:flex; align-items:center; gap:16px; }
.brand { display:flex; align-items:center; gap:9px; font-weight:800; font-size:17px;
  letter-spacing:-.02em; white-space:nowrap; color:var(--text); text-decoration:none; }
.brand .logo { width:26px; height:26px; border-radius:8px; flex:0 0 26px;
  background:linear-gradient(135deg,#2f6df6,#5b8def); display:flex; align-items:center;
  justify-content:center; color:#fff; font-size:14px; font-weight:800; }
.brand em { color:var(--accent); font-style:normal; }
.navlinks { display:flex; gap:3px; margin-left:auto; overflow-x:auto; -webkit-overflow-scrolling:touch; }
.navlinks a { padding:8px 13px; border-radius:9px; text-decoration:none; color:var(--muted);
  font-size:13px; font-weight:600; white-space:nowrap; transition:.15s; }
.navlinks a:hover { background:#f1f4fb; color:var(--text); }
.navlinks a.active { background:#eaf1ff; color:var(--accent); }
section[id] { scroll-margin-top:74px; }
@media (max-width:760px) {
  .grid { grid-template-columns:1fr; }
  .wrap { padding:22px 14px 60px; }
  .addr-card { min-width:0; width:100%; }
  .row { flex-wrap:wrap; }
  .row-actions { width:100%; justify-content:flex-start; }
  .navbar-inner { height:54px; padding:0 12px; gap:8px; }
  .brand { font-size:15px; }
  .brand .logo { width:24px; height:24px; flex-basis:24px; }
  .navlinks a { padding:7px 10px; font-size:12px; }
}
</style>
</head>
<body>
<nav class="navbar">
  <div class="navbar-inner">
    <a class="brand" href="#top"><span class="logo">谝</span>谝寒船 <em>CoolBoat</em></a>
    <div class="navlinks">
      <a href="#upload" class="active">传书</a>
      <a href="#send">扫码</a>
      <a href="#library">书库</a>
      <a href="/ssh" style="color:var(--accent)">SSH 连接</a>
    </div>
  </div>
</nav>
<div class="wrap" id="top">
  <header class="hero">
    <div>
      <div class="eyebrow">LOCAL BOOK DROP</div>
      <h1>Kindle 投书站</h1>
      <p class="sub">在这台电脑上上传，Kindle 浏览器直接下载。全程局域网，不经过云端。<a href="/webclip" style="color:var(--accent);font-weight:600;text-decoration:none;margin-left:8px">iPhone 添加到主屏幕 →</a></p>
    </div>
    <div class="addr-card">
      <div class="addr-label">Kindle 请访问</div>
      <div class="addr-row"><select class="addr" id="addr"><option>读取中…</option></select>
        <button class="btn" id="copy">复制</button></div>
      <a id="kindleLink" href="/kindle" target="_blank">在电脑上预览 Kindle 端页面 →</a>
    </div>
  </header>

  <div class="grid" id="upload">
    <section class="card">
      <h2>上传电子书</h2>
      <div class="drop" id="drop">把文件拖到这里，或 <span class="link" onclick="document.getElementById('file').click()">选择文件</span>
        <div class="hint">可多选：EPUB / AZW3 / MOBI / PDF / TXT / DOCX 等</div></div>
      <input type="file" id="file" multiple hidden>
      <div class="chips" id="chips"></div>
      <div class="actions-top">
        <button class="btn primary" id="upload" disabled>上传到书库</button>
        <span class="hint" id="selInfo"></span>
      </div>
      <div class="progress" id="progress"><i></i></div>
    </section>

    <section class="card">
      <h2>三步送达</h2>
      <ol class="steps">
        <li>Kindle 连上与此电脑相同的 Wi-Fi<small>（路由器需能正常上网，Kindle 浏览器会做联网检测）</small></li>
        <li>在 Kindle 打开「实验性浏览器」，输入左上角地址<small>地址末尾是 /kindle</small></li>
        <li>点击书名下载，回到书架等待索引完成</li>
      </ol>
      <div class="note" id="calibreNote"></div>
    </section>
  </div>

  <section class="card" id="send">
    <div class="toolbar"><h2>传书到 Kindle</h2>
      <span class="hint">让 Kindle 出码，手机来扫</span></div>
    <ol class="steps">
      <li>Kindle 打开实验性浏览器，访问左上角地址（末尾 /kindle）</li>
      <li>Kindle 页面顶部的二维码，用手机「扫一扫」按钮扫它</li>
      <li>手机选书发送，回到 Kindle 点「刷新书架」即可下载</li>
    </ol>
    <div class="qr-btns">
      <button class="btn primary" id="scanBtn">扫一扫 Kindle 上的码</button>
      <button class="btn" id="scanGalleryBtn">从相册选二维码</button>
      <a class="btn" href="/send">直接打开传书页</a>
      <a class="btn" href="/kindle" target="_blank">预览 Kindle 页</a>
      <button class="btn" id="lockBtn">指纹锁：关</button>
    </div>
    <div class="hint" id="bridgeHint">手机上「扫一扫」调起相机；相机打不开时可用「从相册选二维码」（把 Kindle 上的码截图后选图识别）。电脑上请直接打开传书页。</div>
  </section>

  <section class="card" id="library">
    <div class="toolbar">
      <h2>书库 <span id="count"></span></h2>
      <div class="filters">
        <button data-filter="all" class="active">全部</button>
        <button data-filter="ready">Kindle 可读</button>
        <button data-filter="convert">待转换</button>
      </div>
      <input class="search" id="search" placeholder="搜索书名">
      <label class="switch"><input type="checkbox" id="autoConvert">上传后自动转 AZW3</label>
      <button class="btn" id="backup">备份书库</button>
      <button class="btn" id="refresh">刷新</button>
    </div>
    <div id="list"></div>
  </section>

  <footer>局域网本地服务 · 关闭窗口不影响服务运行，按 Ctrl+C 停止</footer>
</div>
<div id="toast"></div>

<script>
const $ = s => document.querySelector(s);
/* 顶部导航：滚动高亮 + 平滑跳转 */
(function(){
  const links = Array.from(document.querySelectorAll('.navlinks a'));
  const targets = links.map(a => document.querySelector(a.getAttribute('href'))).filter(Boolean);
  links.forEach(a => a.addEventListener('click', e => {
    const t = document.querySelector(a.getAttribute('href'));
    if (t) { e.preventDefault(); t.scrollIntoView({behavior:'smooth', block:'start'}); }
  }));
  const onScroll = () => {
    let cur = targets[0];
    for (const t of targets) if (t.getBoundingClientRect().top <= 90) cur = t;
    links.forEach(a => a.classList.toggle('active', a.getAttribute('href') === '#' + (cur && cur.id)));
  };
  window.addEventListener('scroll', onScroll, {passive:true}); onScroll();
})();
let items = [], info = {}, selected = [], filter = 'all', keyword = '', lastUrlsKey = '';
const readyExts = new Set(['azw3','azw','mobi','prc','pdf','txt','kfx']);
const convExts = new Set(['epub','txt','docx','doc','rtf','html','htm','fb2','odt','mobi']);

function esc(s) { return String(s).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c])); }
function size(n) {
  if (n < 1024) return n + ' B';
  if (n < 1048576) return (n/1024).toFixed(1) + ' KB';
  if (n < 1073741824) return (n/1048576).toFixed(1) + ' MB';
  return (n/1073741824).toFixed(2) + ' GB';
}
function toast(msg, err) {
  const el = document.createElement('div');
  el.className = 'toast' + (err ? ' err' : '');
  el.textContent = msg;
  $('#toast').appendChild(el);
  setTimeout(() => el.remove(), 4200);
}
async function api(url, options) {
  const res = await fetch(url, options);
  let data;
  try { data = await res.json(); } catch (e) { throw new Error('服务返回异常'); }
  if (!res.ok || data.ok === false) throw new Error(data.error || '操作失败');
  return data;
}
async function loadInfo() {
  info = await api('/api/info');
  const base = (info.urls && info.urls.length ? info.urls : [location.origin]);
  const sel = $('#addr');
  const key = base.join('|');
  if (key !== lastUrlsKey) {
    lastUrlsKey = key;
    sel.innerHTML = base.map(u => '<option value="' + esc(u) + '/kindle">' + esc(u) + '/kindle</option>').join('');
  }
  const syncLink = () => { $('#kindleLink').href = sel.value; };
  sel.onchange = syncLink; syncLink();
  if (typeof info.auto_convert === 'boolean') $('#autoConvert').checked = info.auto_convert;
  $('#calibreNote').innerHTML = info.calibre
    ? '已检测到 Calibre：EPUB / TXT / DOCX 等可以一键转换成 Kindle 可读的 AZW3。'
    : '未检测到 Calibre。EPUB 无法被 Kindle 直接打开；安装 Calibre 后刷新此页，即可一键转换成 AZW3。';
}
async function loadList() {
  items = (await api('/api/list')).items;
  render();
}
function render() {
  const kw = keyword.trim().toLowerCase();
  const visible = items.filter(i => {
    const ext = i.ext.toLowerCase();
    if (filter === 'ready' && !readyExts.has(ext)) return false;
    if (filter === 'convert' && !(convExts.has(ext) && !readyExts.has(ext))) return false;
    return !kw || i.name.toLowerCase().includes(kw);
  });
  $('#count').textContent = '· ' + items.length + ' 本';
  if (!visible.length) { $('#list').innerHTML = '<div class="empty-list">这里还没有符合条件的书</div>'; return; }
  $('#list').innerHTML = visible.map(i => {
    const ext = i.ext.toLowerCase();
    const ready = readyExts.has(ext);
    const canConv = !ready && convExts.has(ext) && info.calibre;
    const badge = '<span class="badge' + (ready ? ' ready' : '') + '">' + esc(ext) + '</span>';
    const tag = ready ? '' : '<span class="tag">Kindle 不可读</span>';
    const convBtn = canConv ? '<button class="btn" data-act="convert" data-id="' + i.id + '">转 AZW3</button>' : '';
    return '<div class="row">' + badge +
      '<div class="meta"><div class="name">' + esc(i.name) + tag + '</div>' +
      '<div class="small">' + size(i.size) + ' · ' + esc(i.added) + '</div></div>' +
      '<div class="row-actions"><a class="btn primary" href="/d/' + i.id + '">下载</a>' + convBtn +
      '<button class="btn" data-act="rename" data-id="' + i.id + '">重命名</button>' +
      '<button class="btn danger" data-act="delete" data-id="' + i.id + '">删除</button></div></div>';
  }).join('');
}
document.querySelectorAll('.filters button').forEach(b => b.onclick = () => {
  document.querySelectorAll('.filters button').forEach(x => x.classList.remove('active'));
  b.classList.add('active'); filter = b.dataset.filter; render();
});
$('#search').oninput = e => { keyword = e.target.value; render(); };
$('#refresh').onclick = () => { loadList().then(() => toast('书库已刷新')).catch(e => toast(e.message, true)); };

function pick(files) {
  selected = Array.from(files);
  $('#chips').innerHTML = selected.map(f => '<span class="chip">' + esc(f.name) + '</span>').join('');
  $('#selInfo').textContent = selected.length ? '已选择 ' + selected.length + ' 个文件，共 ' + size(selected.reduce((a,f)=>a+f.size,0)) : '';
  $('#upload').disabled = !selected.length;
}
$('#file').onchange = e => pick(e.target.files);
const drop = $('#drop');
['dragenter','dragover'].forEach(ev => drop.addEventListener(ev, e => { e.preventDefault(); drop.classList.add('over'); }));
['dragleave','drop'].forEach(ev => drop.addEventListener(ev, e => { e.preventDefault(); drop.classList.remove('over'); }));
drop.addEventListener('drop', e => pick(e.dataTransfer.files));
drop.onclick = e => { if (e.target.tagName !== 'SPAN') $('#file').click(); };

$('#upload').onclick = () => {
  if (!selected.length) return;
  const fd = new FormData();
  selected.forEach(f => fd.append('files[]', f, f.name));
  const xhr = new XMLHttpRequest();
  $('#progress').style.display = 'block';
  $('#upload').disabled = true;
  xhr.upload.onprogress = e => { if (e.lengthComputable) $('#progress i').style.width = (e.loaded/e.total*100) + '%'; };
  xhr.onload = async () => {
    $('#progress').style.display = 'none'; $('#progress i').style.width = '0';
    $('#upload').disabled = false;
    if (xhr.status >= 200 && xhr.status < 300) {
      let res = {}; try { res = JSON.parse(xhr.responseText); } catch (e) {}
      toast('已上传 ' + (res.items ? res.items.length : selected.length) + ' 个文件');
      pick([]); $('#file').value = ''; await loadList();
    } else { toast('上传失败：HTTP ' + xhr.status, true); }
  };
  xhr.onerror = () => { $('#progress').style.display = 'none'; $('#upload').disabled = false; toast('网络错误，上传失败', true); };
  xhr.open('POST', '/api/upload'); xhr.send(fd);
};

$('#list').onclick = async e => {
  const btn = e.target.closest('button[data-act]');
  if (!btn) return;
  const id = btn.dataset.id, act = btn.dataset.act;
  if (act === 'rename') {
    const cur = items.find(x => x.id === id);
    const nn = prompt('输入新的文件名（含扩展名）', cur ? cur.name : '');
    if (nn === null || !nn.trim() || (cur && nn.trim() === cur.name)) return;
    try { await api('/api/rename', { method:'POST', headers:{'Content-Type':'application/json'}, body: JSON.stringify({id, name: nn.trim()}) });
      toast('已重命名'); await loadList(); } catch (err) { toast(err.message, true); }
  }
  if (act === 'delete') {
    if (!confirm('确定删除这本书？')) return;
    try { await api('/api/delete', { method:'POST', headers:{'Content-Type':'application/json'}, body: JSON.stringify({id}) });
      toast('已删除'); await loadList(); } catch (err) { toast(err.message, true); }
  }
  if (act === 'convert') {
    btn.disabled = true; btn.textContent = '转换中…';
    try { const r = await api('/api/convert', { method:'POST', headers:{'Content-Type':'application/json'}, body: JSON.stringify({id}) });
      toast('已生成 ' + r.item.name); await loadList(); }
    catch (err) { toast('转换失败：' + err.message, true); btn.disabled = false; btn.textContent = '转 AZW3'; }
  }
};
$('#copy').onclick = async () => {
  const text = $('#addr').value;
  try { await navigator.clipboard.writeText(text); }
  catch (e) { const t = document.createElement('textarea'); t.value = text; document.body.appendChild(t); t.select(); document.execCommand('copy'); t.remove(); }
  toast('地址已复制');
};
function hasBridge() { return window.CoolBoat && typeof window.CoolBoat.scan === 'function'; }
function syncLock() {
  const btn = $('#lockBtn');
  if (!window.CoolBoat || typeof window.CoolBoat.lockLabel !== 'function') { btn.style.display = 'none'; return; }
  btn.textContent = '指纹锁：' + window.CoolBoat.lockLabel();
  $('#bridgeHint').textContent = '手机上可直接调起相机扫 Kindle 上的二维码；电脑上请点「直接打开传书页」。';
}
$('#scanBtn').onclick = () => {
  if (hasBridge()) window.CoolBoat.scan();
  else location.href = '/qr';
};
function hasGalleryBridge() { return window.CoolBoat && typeof window.CoolBoat.scanGallery === 'function'; }
$('#scanGalleryBtn').onclick = () => {
  if (hasGalleryBridge()) window.CoolBoat.scanGallery();
  else toast('请在手机 App 里使用此功能', true);
};
if (!hasGalleryBridge()) $('#scanGalleryBtn').style.display = 'none';
$('#lockBtn').onclick = () => {
  if (!window.CoolBoat || typeof window.CoolBoat.toggleLock !== 'function') return;
  window.CoolBoat.toggleLock();
  setTimeout(syncLock, 400);
};
syncLock();
$('#autoConvert').onchange = async e => {
  const on = e.target.checked;
  try {
    await api('/api/settings', { method:'POST', headers:{'Content-Type':'application/json'},
      body: JSON.stringify({auto_convert: on}) });
    toast(on ? '已开启：上传后可转换格式自动转 AZW3' : '已关闭自动转换');
  } catch (err) { e.target.checked = !on; toast(err.message, true); }
};
$('#backup').onclick = () => { toast('正在生成书库备份…'); location.href = '/api/backup'; };
setInterval(() => { loadInfo().catch(() => {}); }, 15000);
loadInfo().catch(e => toast(e.message, true));
loadList().catch(e => toast(e.message, true));
</script>
</body>
</html>"""


# 扫码后落地的手机端上传页：只做一件事，把文件送进书库
SEND_HTML = r"""<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>扫码传书 · 谝寒船</title>
<style>
:root { --bg:#f5f6f8; --card:#fff; --line:#e6e8ec; --text:#1c2230; --muted:#6b7280;
  --accent:#2f6df6; --danger:#d64545; --ok:#14865b; }
* { box-sizing:border-box; }
body { margin:0; background:var(--bg); color:var(--text); font-size:15px; line-height:1.55;
  font-family:-apple-system,BlinkMacSystemFont,"Segoe UI","Microsoft YaHei",sans-serif; }
.wrap { max-width:560px; margin:0 auto; padding:30px 16px 60px; }
.eyebrow { font-size:11px; letter-spacing:.16em; color:var(--accent); font-weight:700; margin-bottom:8px; }
h1 { font-size:27px; margin:0 0 8px; }
.sub { color:var(--muted); margin:0 0 22px; font-size:14px; }
.card { background:var(--card); border:1px solid var(--line); border-radius:16px; padding:20px;
  box-shadow:0 2px 12px rgba(20,30,60,.04); }
.pick { border:2px dashed #cbd2e0; border-radius:12px; padding:38px 14px; text-align:center;
  background:#fafbfe; color:var(--text); font-weight:600; font-size:17px; cursor:pointer; }
.pick small { display:block; font-weight:400; color:var(--muted); font-size:12px; margin-top:10px; }
.chips { display:flex; flex-wrap:wrap; gap:7px; margin-top:14px; }
.chip { background:#eef2fb; border-radius:20px; padding:5px 11px; font-size:12px; word-break:break-all; }
.btn { width:100%; border:0; border-radius:11px; padding:14px; font-size:16px; font-weight:600;
  color:#fff; background:var(--accent); margin-top:16px; }
.btn:disabled { opacity:.45; }
.progress { height:7px; background:#e9edf5; border-radius:7px; overflow:hidden; margin-top:16px; display:none; }
.progress > i { display:block; height:100%; width:0; background:var(--accent); transition:width .1s; }
.msg { margin-top:14px; font-size:14px; display:none; border-radius:10px; padding:12px 14px; }
.msg.ok { display:block; background:#e9f7f0; color:var(--ok); }
.msg.err { display:block; background:#fdecec; color:var(--danger); }
.links { display:flex; gap:18px; justify-content:center; margin-top:22px; font-size:14px; }
.links a { color:var(--accent); text-decoration:none; }
.note { margin-top:24px; background:#fff8e8; color:#7a5b16; font-size:12px; border-radius:10px; padding:12px 14px; }
</style>
</head>
<body>
<div class="wrap">
  <div class="eyebrow">SCAN &amp; SEND</div>
  <h1>传书到书库</h1>
  <p class="sub">从这台手机选书，直接发到 <b id="host"></b> 的书库，Kindle 随即可以下载。</p>
  <div class="card">
    <div class="pick" id="pick">选择电子书<small>可多选 · EPUB / AZW3 / MOBI / PDF / TXT / DOCX …</small></div>
    <input type="file" id="file" multiple hidden>
    <div class="chips" id="chips"></div>
    <button class="btn" id="upload" disabled>发送到书库</button>
    <div class="progress" id="progress"><i></i></div>
    <div class="msg" id="msg"></div>
  </div>
  <div class="links"><a href="/kindle">打开 Kindle 书架 →</a><a href="/">管理页</a></div>
  <div class="note">传完后在 Kindle 实验性浏览器打开 <span id="kindleAddr"></span>，点书名下载即可。</div>
</div>
<script>
const $ = s => document.querySelector(s);
let selected = [];
$('#host').textContent = location.host;
$('#kindleAddr').textContent = location.origin + '/kindle';
function esc(s) { return String(s).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c])); }
function say(text, ok) { const m = $('#msg'); m.className = 'msg ' + (ok ? 'ok' : 'err'); m.textContent = text; }
function pick(files) {
  selected = Array.from(files);
  $('#chips').innerHTML = selected.map(f => '<span class="chip">' + esc(f.name) + '</span>').join('');
  $('#upload').disabled = !selected.length;
  if (selected.length) { $('#msg').className = 'msg'; }
}
$('#pick').onclick = () => $('#file').click();
$('#file').onchange = e => pick(e.target.files);
$('#upload').onclick = () => {
  if (!selected.length) return;
  const fd = new FormData();
  selected.forEach(f => fd.append('files[]', f, f.name));
  const xhr = new XMLHttpRequest();
  $('#progress').style.display = 'block';
  $('#upload').disabled = true;
  xhr.upload.onprogress = e => { if (e.lengthComputable) $('#progress i').style.width = (e.loaded/e.total*100) + '%'; };
  xhr.onload = () => {
    $('#progress').style.display = 'none'; $('#progress i').style.width = '0';
    $('#upload').disabled = false;
    let res = {}; try { res = JSON.parse(xhr.responseText); } catch (e) {}
    if (xhr.status >= 200 && xhr.status < 300 && res.ok !== false) {
      say('已送达 ' + (res.items ? res.items.length : selected.length) + ' 本，Kindle 书架马上就能看到。', true);
      pick([]); $('#file').value = '';
    } else say('发送失败：' + (res.error || 'HTTP ' + xhr.status), false);
  };
  xhr.onerror = () => { $('#progress').style.display = 'none'; $('#upload').disabled = false; say('网络错误，发送失败', false); };
  xhr.open('POST', '/api/upload'); xhr.send(fd);
};
</script>
</body>
</html>"""


# 全屏二维码页：手机 A 打开给手机 B 扫，也可粘贴扫码结果从网址加书
QR_HTML = r"""<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>扫码传书 · 谝寒船</title>
<style>
:root { --bg:#f5f6f8; --card:#fff; --line:#e6e8ec; --text:#1c2230; --muted:#6b7280;
  --accent:#2f6df6; --danger:#d64545; --ok:#14865b; }
* { box-sizing:border-box; }
body { margin:0; background:var(--bg); color:var(--text); font-size:15px; line-height:1.55;
  font-family:-apple-system,BlinkMacSystemFont,"Segoe UI","Microsoft YaHei",sans-serif; }
.wrap { max-width:560px; margin:0 auto; padding:30px 16px 60px; text-align:center; }
.eyebrow { font-size:11px; letter-spacing:.16em; color:var(--accent); font-weight:700; margin-bottom:8px; }
h1 { font-size:27px; margin:0 0 8px; }
.sub { color:var(--muted); margin:0 0 22px; font-size:14px; }
.card { background:var(--card); border:1px solid var(--line); border-radius:16px; padding:22px;
  box-shadow:0 2px 12px rgba(20,30,60,.04); }
#qrbox { width:272px; height:272px; margin:0 auto; padding:8px; background:#fff;
  border:1px solid var(--line); border-radius:14px; }
#qrbox img, #qrbox canvas { width:256px !important; height:256px !important; }
.qr-url { font-family:ui-monospace,Consolas,monospace; font-size:13px; font-weight:600;
  background:#f1f4fb; border-radius:9px; padding:10px 12px; word-break:break-all; margin:16px 0 12px; }
select { border:1px solid var(--line); border-radius:9px; padding:8px 10px; font-size:13px;
  max-width:100%; background:#fff; color:var(--text); }
.btn { border:1px solid var(--line); background:#fff; color:var(--text); border-radius:9px;
  padding:9px 15px; font-size:13px; cursor:pointer; text-decoration:none; display:inline-block; }
.btn.primary { background:var(--accent); border-color:var(--accent); color:#fff; }
.btns { display:flex; gap:9px; justify-content:center; flex-wrap:wrap; }
.steps { text-align:left; margin:20px 0 0; padding-left:22px; font-size:13px; }
.steps li { margin-bottom:8px; }
.note { margin-top:18px; background:#fff8e8; color:#7a5b16; font-size:12px;
  border-radius:10px; padding:12px 14px; text-align:left; }
.fetch { margin-top:18px; text-align:left; border-top:1px solid var(--line); padding-top:18px; }
.fetch h2 { font-size:15px; margin:0 0 8px; }
.fetch p { font-size:12px; color:var(--muted); margin:0 0 10px; }
.fetch input { width:100%; border:1px solid var(--line); border-radius:9px; padding:10px 12px;
  font-size:13px; outline:none; }
.fetch input:focus { border-color:var(--accent); }
#fetchMsg { font-size:13px; margin-top:9px; }
.links { display:flex; gap:18px; justify-content:center; margin-top:22px; font-size:14px; }
.links a { color:var(--accent); text-decoration:none; }
</style>
</head>
<body>
<div class="wrap">
  <div class="eyebrow">SCAN &amp; SEND</div>
  <h1>扫码传书</h1>
  <p class="sub">推荐让 Kindle 打开 /kindle 后，用手机扫它页面上的二维码。这里提供一个备用二维码，也可以放到任意屏幕上给手机扫。</p>
  <div class="card">
    <div id="qrbox"></div>
    <div class="qr-url" id="qrUrl">读取中…</div>
    <select id="addr"></select>
    <div class="btns" style="margin-top:14px">
      <button class="btn" id="copy">复制地址</button>
      <a class="btn primary" href="/send">本机打开传书页</a>
    </div>
    <ol class="steps">
      <li>两台设备连同一个 Wi-Fi，或连到这台手机开的热点</li>
      <li>手机用相机 / 微信扫 Kindle 书架页顶部的二维码（或本页二维码）</li>
      <li>在打开的页面选择电子书，点「发送到书库」</li>
      <li>Kindle 点「刷新书架」，书名出现后点击下载</li>
    </ol>
    <div class="note">扫码打不开时，多半是选到了蜂窝网络的 10.x 地址。在上面的下拉框换成 192.168.x 再扫；若用手机热点，请关闭 AP 隔离。</div>
    <div class="fetch">
      <h2>扫到了书籍网址？</h2>
      <p>用手机扫别的二维码得到下载链接时，粘贴到这里，由本机抓取并加入书库。</p>
      <input id="fetchUrl" placeholder="http://…/book.epub">
      <div style="margin-top:10px"><button class="btn primary" id="fetchBtn">从网址加入书库</button></div>
      <div id="fetchMsg"></div>
    </div>
  </div>
  <div class="links"><a href="/">管理页</a><a href="/kindle">Kindle 书架</a></div>
</div>
<script src="/qr.js"></script>
<script>
const $ = s => document.querySelector(s);
let qrObj = null, urls = [], lastQrText = '', lastUrlKey = '';
function currentSend() { const u = $('#addr').value; return u ? u + '/send' : location.origin + '/send'; }
function drawQr() {
  const text = currentSend();
  $('#qrUrl').textContent = text;
  $('#kindleAddr').textContent = ($('#addr').value || location.origin) + '/kindle';
  if (text === lastQrText && qrObj) return;
  lastQrText = text;
  if (typeof QRCode === 'undefined') { $('#qrbox').innerHTML = '<div style="padding:100px 0;color:#d64545">二维码组件未加载</div>'; return; }
  try {
    if (!qrObj) qrObj = new QRCode($('#qrbox'), { text: text, width: 256, height: 256,
      colorDark: '#1c2230', colorLight: '#ffffff', correctLevel: QRCode.CorrectLevel.M });
    else { qrObj.clear(); qrObj.makeCode(text); }
  } catch (e) { $('#qrbox').innerHTML = '<div style="padding:100px 0;color:#d64545">二维码生成失败</div>'; }
}
$('#addr').onchange = drawQr;
$('#copy').onclick = async () => {
  const text = currentSend();
  try { await navigator.clipboard.writeText(text); }
  catch (e) { const t = document.createElement('textarea'); t.value = text; document.body.appendChild(t); t.select(); document.execCommand('copy'); t.remove(); }
  $('#copy').textContent = '已复制'; setTimeout(() => $('#copy').textContent = '复制地址', 1600);
};
$('#fetchBtn').onclick = async () => {
  const url = $('#fetchUrl').value.trim();
  const msg = $('#fetchMsg');
  if (!url) { msg.textContent = '请先粘贴网址'; msg.style.color = '#d64545'; return; }
  msg.style.color = '#6b7280'; msg.textContent = '正在抓取…';
  try {
    const res = await fetch('/api/fetch', { method:'POST', headers:{'Content-Type':'application/json'}, body: JSON.stringify({url: url}) });
    const data = await res.json();
    if (!res.ok || data.ok === false) throw new Error(data.error || '抓取失败');
    msg.style.color = '#14865b'; msg.textContent = '已加入书库：' + data.item.name;
    $('#fetchUrl').value = '';
  } catch (e) { msg.style.color = '#d64545'; msg.textContent = '失败：' + e.message; }
};
async function refreshInfo() {
  try {
    const info = await (await fetch('/api/info')).json();
    const next = (info.urls && info.urls.length) ? info.urls : [location.origin];
    const key = next.join('|');
    if (key !== lastUrlKey) {
      lastUrlKey = key;
      const old = $('#addr').value;
      urls = next;
      $('#addr').innerHTML = urls.map(u => '<option value="' + u + '">' + u + '</option>').join('');
      const q = new URLSearchParams(location.search).get('u');
      if (q && urls.indexOf(q) >= 0) $('#addr').value = q;
      else if (urls.indexOf(old) >= 0) $('#addr').value = old;
    }
  } catch (e) {
    if (!$('#addr').options.length) $('#addr').innerHTML = '<option value="' + location.origin + '">' + location.origin + '</option>';
  }
  drawQr();
}
refreshInfo();
setInterval(refreshInfo, 15000);
</script>
</body>
</html>"""


# 二维码生成库（qrcodejs 1.0.0, MIT），离线内置，避免扫码功能依赖外网
QR_LIB_JS = (Path(__file__).with_name("qrcode.min.js")).read_text(encoding="utf-8") if (Path(__file__).with_name("qrcode.min.js")).is_file() else ""
# Kindle 实验性浏览器对 Canvas 支持不稳，用纯表格渲染的二维码库（qrcode-generator 1.4.4, MIT）
QRGEN_LIB_JS = (Path(__file__).with_name("qrcode-generator.js")).read_text(encoding="utf-8") if (Path(__file__).with_name("qrcode-generator.js")).is_file() else ""

# Kindle 书架页顶部的扫码区域，手机扫这个码可直接打开传书页
KINDLE_QR_HTML = """
<div class="qrpanel">
  <h2>手机扫这个码传书给我</h2>
  <div id="kindleQr" style="text-align:center"></div>
  <p class="qrhint">用手机相机或微信扫一扫，打开传书页选书发送；发送后点下面的刷新书架。</p>
  <p><a href="/kindle">刷新书架</a></p>
</div>
<script src="/qrgen.js"></script>
<script>
(function () {
  var box = document.getElementById('kindleQr');
  if (!box) return;
  if (typeof qrcode === 'undefined') { box.innerHTML = '<p>二维码组件未加载</p>'; return; }
  try {
    var qr = qrcode(0, 'M');
    qr.addData(location.origin + '/send');
    qr.make();
    box.innerHTML = '<div align="center">' + qr.createTableTag(6, 4) + '</div>';
  } catch (e) { box.innerHTML = '<p>二维码生成失败</p>'; }
})();
</script>
"""


# ---------------------------------------------------------------- HTTP 服务

ICON_SVG = (
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">'
    '<rect width="64" height="64" rx="14" fill="#2f6df6"/>'
    '<path d="M18 14h22l8 8v28H18z" fill="#fff"/>'
    '<path d="M40 14v9h8" fill="#cfe0ff"/>'
    '<path d="M24 30h16M24 36h16M24 42h11" stroke="#2f6df6" stroke-width="3"/></svg>'
).encode("utf-8")


MAX_FETCH = 50 * 1024 * 1024  # 扫码从网址加书的单文件上限
MIME_EXT = {
    "application/epub+zip": "epub", "application/pdf": "pdf", "text/plain": "txt",
    "application/x-mobipocket-ebook": "mobi", "application/vnd.amazon.ebook": "azw3",
    "application/msword": "doc", "application/rtf": "rtf", "text/html": "html",
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document": "docx",
    "application/vnd.oasis.opendocument.text": "odt", "application/octet-stream": "bin",
}


def fetch_remote(url: str, dest_dir: Path) -> tuple[str, Path]:
    """流式抓取扫码得到的书籍网址，返回（文件名, 临时文件路径）。只允许 http/https。"""
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        raise ValueError("只支持 http/https 网址")
    req = urllib.request.Request(url, headers={"User-Agent": "CoolBoat/1.2", "Accept": "*/*"})
    tmp = dest_dir / (uuid.uuid4().hex + ".fetch")
    try:
        total = 0
        with urllib.request.urlopen(req, timeout=20) as resp:
            ctype = resp.headers.get("Content-Type", "").split(";")[0].strip().lower()
            disp = resp.headers.get("Content-Disposition", "")
            final_url = resp.geturl()
            with tmp.open("wb") as out:
                while True:
                    chunk = resp.read(65536)
                    if not chunk:
                        break
                    total += len(chunk)
                    if total > MAX_FETCH:
                        raise ValueError("文件超过 50 MB 上限")
                    out.write(chunk)
        if total == 0:
            raise ValueError("网址没有返回内容")
        m = re.search(r"filename\*=UTF-8''([^;]+)", disp, re.I)
        if m:
            name = urllib.parse.unquote(m.group(1).strip().strip('"'))
        else:
            m = re.search(r'filename="?([^";]+)"?', disp, re.I)
            name = m.group(1).strip() if m else urllib.parse.unquote(Path(urllib.parse.urlparse(final_url).path).name)
        if not name or name in ("/", ""):
            name = "book"
        if "." not in name and ctype in MIME_EXT:
            name += "." + MIME_EXT[ctype]
        return name, tmp
    except Exception:
        tmp.unlink(missing_ok=True)
        raise


class Handler(BaseHTTPRequestHandler):
    server_version = "KindleDrop/" + VERSION
    protocol_version = "HTTP/1.1"
    library: Library
    password: str | None = None
    calibre: str | None = None
    port: int = 80
    settings: dict = {"auto_convert": False}
    settings_path: Path | None = None

    def log_message(self, fmt: str, *args) -> None:
        sys.stderr.write("  %s - %s\n" % (self.address_string(), fmt % args))

    def _send(self, status: int, body: bytes, ctype: str, extra: dict | None = None) -> None:
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        # 允许 Web Clip 页面被部署在别的地址后跨域调用本机服务
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type")
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _json(self, data: dict, status: int = 200) -> None:
        body = json.dumps(data, ensure_ascii=False).encode("utf-8")
        self._send(status, body, "application/json; charset=utf-8")

    def _html(self, text: str, status: int = 200) -> None:
        self._send(status, text.encode("utf-8"), "text/html; charset=utf-8")

    def _error(self, msg: str, status: int = 400) -> None:
        self._json({"ok": False, "error": msg}, status)

    def _need_auth(self) -> bool:
        if not self.password:
            return False
        header = self.headers.get("Authorization", "")
        if not header.startswith("Basic "):
            return True
        try:
            _, pwd = base64.b64decode(header[6:]).decode("utf-8").split(":", 1)
        except Exception:
            return True
        return not hmac.compare_digest(pwd, self.password)

    def _auth_challenge(self) -> None:
        self._send(401, b"Unauthorized", "text/plain; charset=utf-8",
                   {"WWW-Authenticate": 'Basic realm="Kindle Drop", charset="UTF-8"'})

    def _read_body(self) -> bytes:
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            raise ValueError("Content-Length 无效")
        if length <= 0 or length > MAX_REQUEST:
            raise ValueError("请求体过大或为空")
        return self.rfile.read(length)

    def do_HEAD(self) -> None:
        self.do_GET()

    def do_OPTIONS(self) -> None:
        self._send(204, b"", "text/plain; charset=utf-8")

    def do_GET(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        path = urllib.parse.unquote(parsed.path)

        if path == "/icon.svg":
            return self._send(200, ICON_SVG, "image/svg+xml")
        if path == "/webclip":
            return self._html(WEBCLIP_HTML or "<h1>缺少 webclip.html</h1>")
        if path == "/webclip-icon.png":
            return self._send(200, WEBCLIP_ICON, "image/png")
        if path == "/ssh":
            return self._html(SSH_HTML or "<h1>缺少 ssh_page.html</h1>")

        if path == "/qr.js":
            return self._send(200, QR_LIB_JS.encode("utf-8"), "application/javascript; charset=utf-8")
        if path == "/qrgen.js":
            return self._send(200, QRGEN_LIB_JS.encode("utf-8"), "application/javascript; charset=utf-8")
        if path == "/send":
            return self._html(SEND_HTML)
        if path == "/qr":
            return self._html(QR_HTML)

        if path == "/kindle":
            query = urllib.parse.parse_qs(parsed.query)
            show_all = query.get("all", ["0"])[0] == "1"
            return self._html(render_kindle_page(self.library.list(), show_all))

        if path.startswith("/d/"):
            item_id = path[3:]
            item = self.library.get(item_id)
            if item is None:
                return self._error("文件不存在", 404)
            filepath = self.library.root / item["stored"]
            if not filepath.is_file():
                return self._error("文件已丢失", 404)
            data = filepath.read_bytes()
            ext = item["ext"].lower()
            ctype = "application/pdf" if ext == "pdf" else (
                "text/plain; charset=utf-8" if ext == "txt" else "application/octet-stream")
            ascii_name = re.sub(r"[^\x20-\x7e]", "_", item["name"])
            disp = 'attachment; filename="' + ascii_name + '"; filename*=UTF-8\'\'' + urllib.parse.quote(item["name"])
            return self._send(200, data, ctype, {"Content-Disposition": disp})

        if self._need_auth():
            return self._auth_challenge()

        if path == "/":
            return self._html(MANAGEMENT_HTML)
        if path == "/api/info":
            scheme = "https" if self.headers.get("X-Forwarded-Proto") == "https" else "http"
            suffix = "" if self.port == 80 else f":{self.port}"
            urls = [f"{scheme}://{ip}{suffix}" for ip in lan_ips()]
            return self._json({"ok": True, "urls": urls, "calibre": bool(self.calibre),
                               "version": VERSION,
                               "auto_convert": self.settings.get("auto_convert", False)})
        if path == "/api/list":
            return self._json({"ok": True, "items": self.library.list()})
        if path == "/api/settings":
            return self._json({"ok": True, **self.settings})
        if path == "/api/backup":
            buf = io.BytesIO()
            with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
                index = self.library.root / "library.json"
                if index.is_file():
                    z.write(index, "library.json")
                if self.settings_path and self.settings_path.is_file():
                    z.write(self.settings_path, "settings.json")
                for item in self.library.list():
                    f = self.library.root / item["stored"]
                    if f.is_file():
                        z.write(f, "books/" + item["stored"])
            name = "KindleDrop-backup-" + time.strftime("%Y%m%d") + ".zip"
            return self._send(200, buf.getvalue(), "application/zip",
                              {"Content-Disposition": 'attachment; filename="' + name + '"'})

        self._error("页面不存在", 404)

    def do_POST(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        if path not in ("/api/upload", "/api/delete", "/api/convert", "/api/rename",
                        "/api/fetch", "/api/settings"):
            return self._error("接口不存在", 404)
        if self._need_auth():
            return self._auth_challenge()
        try:
            if path == "/api/upload":
                ctype = self.headers.get("Content-Type", "")
                if "multipart/form-data" not in ctype:
                    raise ValueError("请使用 multipart/form-data 上传")
                files = parse_multipart(self._read_body(), ctype)
                if not files:
                    raise ValueError("没有收到文件")
                added = [self.library.add_stream(io.BytesIO(data), name) for name, data in files]
                if self.settings.get("auto_convert") and self.calibre:
                    for item in added:
                        if item["ext"] in CONVERTIBLE_EXTS and item["ext"] not in KINDLE_EXTS:
                            try:
                                self.library.convert(item["id"], self.calibre)
                            except Exception:
                                pass
                return self._json({"ok": True, "items": added})

            payload = json.loads(self._read_body().decode("utf-8"))
            if path == "/api/fetch":
                name, tmp = fetch_remote(str(payload.get("url", "")).strip(), self.library.root)
                try:
                    with tmp.open("rb") as f:
                        item = self.library.add_stream(f, name)
                finally:
                    tmp.unlink(missing_ok=True)
                if self.settings.get("auto_convert") and self.calibre:
                    if item["ext"] in CONVERTIBLE_EXTS and item["ext"] not in KINDLE_EXTS:
                        try:
                            self.library.convert(item["id"], self.calibre)
                        except Exception:
                            pass
                return self._json({"ok": True, "item": item})
            if path == "/api/settings":
                if "auto_convert" in payload:
                    self.settings["auto_convert"] = bool(payload["auto_convert"])
                if self.settings_path:
                    self.settings_path.write_text(json.dumps(self.settings, ensure_ascii=False), encoding="utf-8")
                return self._json({"ok": True, **self.settings})
            item_id = str(payload.get("id", ""))
            if path == "/api/delete":
                if not self.library.delete(item_id):
                    raise ValueError("文件不存在")
                return self._json({"ok": True})
            if path == "/api/rename":
                item = self.library.rename(item_id, str(payload.get("name", "")))
                return self._json({"ok": True, "item": item})
            if path == "/api/convert":
                if not self.calibre:
                    raise ValueError("未检测到 Calibre，请先安装")
                item = self.library.convert(item_id, self.calibre)
                return self._json({"ok": True, "item": item})
        except Exception as exc:
            self._error(str(exc) or exc.__class__.__name__, 400)


def main() -> None:
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
        sys.stderr.reconfigure(encoding="utf-8")
    parser = argparse.ArgumentParser(description="Kindle 局域网投书站")
    parser.add_argument("--host", default="0.0.0.0", help="监听地址，默认 0.0.0.0")
    parser.add_argument("--port", type=int, default=80, help="端口，默认 80（不可用时自动退回 8080）")
    parser.add_argument("--library", default="./books", help="书库目录，默认 ./books")
    parser.add_argument("--password", default=None, help="管理页口令（可选，Kindle 下载页不受保护）")
    parser.add_argument("--open", action="store_true", help="启动后自动打开管理页")
    args = parser.parse_args()

    library_root = Path(args.library).expanduser().resolve()
    library = Library(library_root)
    calibre = find_calibre()

    settings_path = library_root / "settings.json"
    settings = {"auto_convert": False}
    try:
        settings["auto_convert"] = bool(json.loads(settings_path.read_text(encoding="utf-8")).get("auto_convert", False))
    except Exception:
        pass
    Handler.library = library
    Handler.password = args.password
    Handler.calibre = calibre
    Handler.settings = settings
    Handler.settings_path = settings_path

    candidates = [args.port]
    if args.port == 80:
        candidates.append(8080)
    server = None
    actual_port = args.port
    for candidate_port in candidates:
        try:
            server = ThreadingHTTPServer((args.host, candidate_port), Handler)
            actual_port = candidate_port
            break
        except OSError:
            if candidate_port == 80:
                print("  80 端口不可用，自动改用 8080")
                continue
            raise
    Handler.port = actual_port
    server.daemon_threads = True

    print("\n  Kindle 投书站已启动")
    print("  ---------------------------------------------")
    for ip in lan_ips() or ["127.0.0.1"]:
        print(f"  管理页:   http://{ip}:{actual_port}/")
        print(f"  Kindle:   http://{ip}:{actual_port}/kindle")
        print(f"  扫码传书: http://{ip}:{actual_port}/qr  (扫码后打开 /send)")
        print(f"  Web Clip: http://{ip}:{actual_port}/webclip  (iPhone 添加到主屏幕)")
        print("  ---------------------------------------------")
    print(f"  书库目录: {library_root}")
    print(f"  Calibre:  {calibre or '未检测到（EPUB 需安装 Calibre 后才能转换）'}")
    print("  停止服务: 按 Ctrl+C\n")

    if args.open:
        urls = lan_ips()
        target = f"http://{urls[0] if urls else '127.0.0.1'}:{actual_port}/"
        threading.Timer(0.8, lambda: webbrowser.open(target)).start()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n  服务已停止")
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
