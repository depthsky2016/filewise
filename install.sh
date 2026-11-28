#!/bin/bash
# Filewise 一键安装脚本
# 用法：curl -fsSL https://dl-filewise.gatheon.com/install.sh | bash
#
# 做的事：读 appcast-slim.xml 拿最新版 DMG → 下载 → 挂载 → 装到 /Applications → 去隔离属性 → 启动
# 全程中文提示，不依赖 Homebrew；已装最新版时直接启动，不重复下载。
set -euo pipefail

APP_DISPLAY="Filewise"
APP_BUNDLE="Filewise.app"
APPCAST_URL="https://dl-filewise.gatheon.com/appcast-slim.xml"
MIN_OS="14.0"
HOMEPAGE="https://filewise.gatheon.com"

BLUE='\033[0;34m'; GREEN='\033[0;32m'; RED='\033[0;31m'; NC='\033[0m'

# 「已是最新版」判断：比较 build 号（整数、单调递增），不再比 shortVersionString 字符串相等——
# 字符串相等对灰度/回滚号（如 0.6.0 vs 0.6.0-beta.1）不可靠，build 号才是唯一单调真源。
# 本机 build ≥ 远端 build 就算最新（覆盖「本机比 appcast 更新」的场景，不强制强制降级）。
# 抽成函数方便离线单测：GuiweiApp/Tests/install_sh_test.sh 直接抠出这段函数体单独跑三组断言。
is_build_up_to_date() {
  local local_build="${1:-}" remote_build="${2:-}"
  [[ "$local_build" =~ ^[0-9]+$ ]] || return 1
  [[ "$remote_build" =~ ^[0-9]+$ ]] || return 1
  [ "$local_build" -ge "$remote_build" ]
}

echo -e "${BLUE}▶ ${APP_DISPLAY} 安装程序${NC}"

OS_VER="$(sw_vers -productVersion)"
if [ "$(printf '%s\n%s\n' "$MIN_OS" "$OS_VER" | sort -V | head -n1)" != "$MIN_OS" ]; then
  echo -e "${RED}✗ 需要 macOS ${MIN_OS} 及以上，当前系统 ${OS_VER}，请先升级系统${NC}"
  exit 1
fi

WORKDIR="$(mktemp -d)"
MOUNT_POINT=""
cleanup() {
  [ -n "$MOUNT_POINT" ] && hdiutil detach "$MOUNT_POINT" -quiet >/dev/null 2>&1 || true
  rm -rf "$WORKDIR"
}
trap cleanup EXIT

echo -e "${BLUE}▶ 1/5 获取最新版本信息…${NC}"
APPCAST="$(curl -fsSL "$APPCAST_URL")"
DMG_URL="$(echo "$APPCAST" | grep -o 'url="[^"]*\.dmg[^"]*"' | head -1 | sed -E 's/^url="(.*)"$/\1/')"
VERSION="$(echo "$APPCAST" | grep -o '<sparkle:shortVersionString>[^<]*' | head -1 | sed 's/<sparkle:shortVersionString>//')"
REMOTE_BUILD="$(echo "$APPCAST" | grep -o '<sparkle:version>[^<]*' | head -1 | sed 's/<sparkle:version>//')"

if [ -z "$DMG_URL" ]; then
  echo -e "${RED}✗ 未能获取下载地址，请手动访问 ${HOMEPAGE} 下载${NC}"
  exit 1
fi
echo -e "${GREEN}  ✓ 最新版本 v${VERSION}（build ${REMOTE_BUILD}）${NC}"

if [ -n "$REMOTE_BUILD" ] && [ -d "/Applications/${APP_BUNDLE}" ]; then
  CURRENT_BUILD="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "/Applications/${APP_BUNDLE}/Contents/Info.plist" 2>/dev/null || echo "")"
  if is_build_up_to_date "$CURRENT_BUILD" "$REMOTE_BUILD"; then
    echo -e "${GREEN}  ✓ 已是最新版（本机 build ${CURRENT_BUILD} ≥ 远端 build ${REMOTE_BUILD}），直接启动${NC}"
    open "/Applications/${APP_BUNDLE}"
    exit 0
  fi
fi

DMG_PATH="${WORKDIR}/pkg.dmg"
echo -e "${BLUE}▶ 2/5 下载安装包…${NC}"
curl -fL --progress-bar "$DMG_URL" -o "$DMG_PATH"

echo -e "${BLUE}▶ 3/5 挂载安装包…${NC}"
PLIST_FILE="${WORKDIR}/attach.plist"
hdiutil attach -plist -nobrowse -noautoopen "$DMG_PATH" > "$PLIST_FILE"
MOUNT_POINT="$(/usr/libexec/PlistBuddy -c "Print :system-entities" "$PLIST_FILE" 2>/dev/null | awk -F'= ' '/mount-point/ {print $2}' | tail -1)"

if [ -z "$MOUNT_POINT" ] || [ ! -d "${MOUNT_POINT}/${APP_BUNDLE}" ]; then
  echo -e "${RED}✗ 安装包里没找到 ${APP_BUNDLE}${NC}"
  exit 1
fi

echo -e "${BLUE}▶ 4/5 安装到 /Applications…${NC}"
pkill -f "/Applications/${APP_BUNDLE}" 2>/dev/null || true
sleep 1
rm -rf "/Applications/${APP_BUNDLE}"
cp -R "${MOUNT_POINT}/${APP_BUNDLE}" /Applications/
xattr -dr com.apple.quarantine "/Applications/${APP_BUNDLE}" 2>/dev/null || true

# 装渠道标记：客户端遥测读它来标注 launch 的安装渠道（curl 一键装 vs 手动拖拽 DMG）。
mkdir -p "$HOME/Library/Application Support/Filewise"
printf 'curl' > "$HOME/Library/Application Support/Filewise/install-channel"

hdiutil detach "$MOUNT_POINT" -quiet >/dev/null 2>&1 || true
MOUNT_POINT=""

echo -e "${BLUE}▶ 5/5 启动…${NC}"
open "/Applications/${APP_BUNDLE}"

echo ""
echo -e "${GREEN}✅ ${APP_DISPLAY} v${VERSION} 已装好${NC}"
echo -e "${BLUE}下一步：${NC}首次启动会在本地下载 AI 模型（约 2GB，仅一次；若已开启 Apple 智能则免下载），模型和你的文件都只在本机、永不上云。"
