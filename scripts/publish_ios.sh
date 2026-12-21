#!/usr/bin/env bash
# 一键把 iOS 工程推到 GitHub 并触发云端编译，产出未签名 IPA。
# 前提：已安装 Git、已有 GitHub 账号、已在本机执行过 git config user.name/user.email。
#
# 用法：
#   bash scripts/publish_ios.sh <你的GitHub用户名> [仓库名]
# 例：
#   bash scripts/publish_ios.sh wayne coolboat-ios

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

USER_NAME="${1:-}"
REPO_NAME="${2:-coolboat-ios}"
if [ -z "$USER_NAME" ]; then
  echo "用法: bash scripts/publish_ios.sh <GitHub用户名> [仓库名]" >&2
  exit 1
fi

command -v git >/dev/null 2>&1 || { echo "错误：未找到 git，请先安装 Git for Windows"; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "错误：未找到 curl"; exit 1; }

if [ ! -f server.py ] || [ ! -d ios_build ]; then
  echo "错误：脚本必须在项目根目录（含 server.py 与 ios_build/）执行" >&2
  exit 1
fi

# ---- 1. 检查 git 身份 ----
if ! git config user.email >/dev/null 2>&1; then
  echo "尚未配置 git 身份，请先执行："
  echo "  git config --global user.name \"你的名字\""
  echo "  git config --global user.email \"你的邮箱\""
  exit 1
fi

# ---- 2. 初始化仓库并提交 ----
if [ ! -d .git ]; then
  echo "[1/4] 初始化 git 仓库"
  git init -q
fi
# workflow 监听 main 分支，无论原分支名是什么都统一成 main
git branch -M main

git add -A
if git diff --cached --quiet; then
  echo "[2/4] 没有需要提交的新改动"
else
  echo "[2/4] 提交工程改动"
  git commit -q -m "iOS 工程：Kindle 传书 App（含预编译 Kindling 转换引擎）"
fi

# ---- 3. 绑定远端并推送 ----
REMOTE="https://github.com/$USER_NAME/$REPO_NAME.git"
if git remote get-url origin >/dev/null 2>&1; then
  git remote set-url origin "$REMOTE"
else
  git remote add origin "$REMOTE"
fi

echo "[3/4] 推送到 $REMOTE"
if ! git push -u origin main; then
  cat >&2 <<'EOF'

推送失败。通常是仓库还没在 GitHub 上创建，或没有推送权限。

请先在浏览器打开下面地址创建一个空仓库（不要勾选 README / .gitignore）：
  https://github.com/new?name=REPO_NAME

创建后重新运行本脚本即可。
EOF
  exit 1
fi

# ---- 4. 等待云端编译 ----
# workflow 在 push 到 main 时自动触发，无需 API 调用。
echo ""
echo "[4/4] 已推送，GitHub Actions 会自动开始云端编译"
echo ""
echo "查看进度： https://github.com/$USER_NAME/$REPO_NAME/actions"
echo "编译完成后（约 3-8 分钟）："
echo "  1) 打开上面的 Actions 页面，点开最新一次 'Build unsigned IPA'"
echo "  2) 在页面底部 Artifacts 区域下载 'CoolBoat-unsigned-ipa'"
echo "  3) 解压得到 CoolBoat-unsigned.ipa"
echo "  4) 用 Sideloadly / AltStore / 爱思助手 签名后安装到 iPhone"
echo ""
echo "提示：若 Actions 页面提示 workflow 需要手动批准，请点开运行详情页的 'Approve'。"
