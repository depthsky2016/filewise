#!/bin/bash
# 从源码构建 Filewise.app，产物在 dist/Filewise.app。
# Build Filewise.app from source. Output: dist/Filewise.app
#
# 需要：macOS 14 或更新、Apple 芯片、Xcode（含命令行工具，Swift 5.9 或更新）、python3。
#
# 可用的环境变量：
#   CODESIGN_IDENTITY        签名身份；不设就用 ad-hoc 签名（codesign --sign -）
#   FILEWISE_BUNDLE_ID       Bundle ID，默认 dev.local.filewise
#   FILEWISE_VERSION         版本号，默认 0.9.3
#   FILEWISE_BUILD           build 号，默认 43
#   FILEWISE_FEED_URL 和 FILEWISE_SU_PUBLIC_KEY
#                            两个都设了才写入 Sparkle 自动更新配置；默认不带自动更新
#   FILEWISE_TELEMETRY_ENDPOINT / FILEWISE_OPTIN_ENDPOINT
#                            匿名统计的接收地址；默认空，自行构建的包不发送任何统计
#
# 这个脚本不会安装到 /Applications、不会结束任何进程、不做公证、不上传任何东西。
# 模型不随包：首次启动时在本机下载（见 README）。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT/GuiweiApp"

BUNDLE_ID="${FILEWISE_BUNDLE_ID:-dev.local.filewise}"
VERSION="${FILEWISE_VERSION:-0.9.3}"
BUILD="${FILEWISE_BUILD:-43}"
APP="$ROOT/dist/Filewise.app"

echo "▶ 1/7 多语言检查与生成"
python3 Localization/loc.py check
python3 Localization/loc.py build

echo "▶ 2/7 编译（release）"
swift build -c release
BIN_PATH="$(swift build -c release --show-bin-path)"

echo "▶ 3/7 组装 $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN_PATH/Guiwei" "$APP/Contents/MacOS/Guiwei"
for tool in fw filewise-mcp; do
  [ -x "$BIN_PATH/$tool" ] && cp "$BIN_PATH/$tool" "$APP/Contents/Resources/$tool"
done
cp "$ROOT/THIRD-PARTY-NOTICES.md" "$APP/Contents/Resources/THIRD-PARTY-NOTICES.md"
cp "$ROOT/assets/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
for LPROJ in Localization/generated/*.lproj; do
  [ -d "$LPROJ" ] && cp -R "$LPROJ" "$APP/Contents/Resources/"
done
for LPROJ in Localization/InfoPlist/*.lproj; do
  [ -d "$LPROJ" ] || continue
  mkdir -p "$APP/Contents/Resources/$(basename "$LPROJ")"
  cp "$LPROJ/InfoPlist.strings" "$APP/Contents/Resources/$(basename "$LPROJ")/"
done
[ -d "$BIN_PATH/llama.framework" ] && [ -d "$BIN_PATH/Sparkle.framework" ] \
  || { echo "✗ 找不到 llama.framework / Sparkle.framework（$BIN_PATH）"; exit 1; }
cp -R "$BIN_PATH/llama.framework" "$APP/Contents/Frameworks/llama.framework"
cp -R "$BIN_PATH/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/Guiwei" 2>/dev/null || true

echo "▶ 4/7 写 Info.plist"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Filewise</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key>
  <array><string>en</string><string>zh-Hans</string></array>
  <key>CFBundleDisplayName</key><string>Filewise</string>
  <key>CFBundleExecutable</key><string>Guiwei</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSMultipleInstancesProhibited</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>NSAppleEventsUsageDescription</key><string>Filewise uses Finder to empty the Trash and to read the folder you are currently viewing.</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Folder</string>
      <key>CFBundleTypeRole</key><string>Editor</string>
      <key>LSItemContentTypes</key><array><string>public.folder</string><string>public.directory</string></array>
      <key>LSHandlerRank</key><string>Alternate</string>
    </dict>
  </array>
  <key>UTExportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key><string>fyi.filewise.sidebar-favorite</string>
      <key>UTTypeDescription</key><string>Filewise sidebar favorite</string>
      <key>UTTypeConformsTo</key><array><string>public.data</string></array>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>fyi.filewise.pane-tab</string>
      <key>UTTypeDescription</key><string>Filewise pane tab</string>
      <key>UTTypeConformsTo</key><array><string>public.data</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST
PB=/usr/libexec/PlistBuddy
PLIST_FILE="$APP/Contents/Info.plist"
"$PB" -c "Add :CFBundleIdentifier string $BUNDLE_ID" "$PLIST_FILE"
"$PB" -c "Add :CFBundleShortVersionString string $VERSION" "$PLIST_FILE"
"$PB" -c "Add :CFBundleVersion string $BUILD" "$PLIST_FILE"
"$PB" -c "Add :NSHumanReadableCopyright string © 2026 Gatheon" "$PLIST_FILE"
# 可选：Sparkle 自动更新。两个变量都设置才写入；没写入时 App 不启动更新器，菜单里也没有「检查更新」。
if [ -n "${FILEWISE_FEED_URL:-}" ] && [ -n "${FILEWISE_SU_PUBLIC_KEY:-}" ]; then
  "$PB" -c "Add :SUFeedURL string $FILEWISE_FEED_URL" "$PLIST_FILE"
  "$PB" -c "Add :SUPublicEDKey string $FILEWISE_SU_PUBLIC_KEY" "$PLIST_FILE"
  "$PB" -c "Add :SUEnableAutomaticChecks bool true" "$PLIST_FILE"
  "$PB" -c "Add :SUAutomaticallyUpdate bool true" "$PLIST_FILE"
  echo "  已写入 Sparkle 更新源"
else
  echo "  未设置 FILEWISE_FEED_URL / FILEWISE_SU_PUBLIC_KEY：不带自动更新"
fi
# 可选：匿名统计端点。不设置则不发送任何统计（见 Sources/Guiwei/Telemetry.swift）。
if [ -n "${FILEWISE_TELEMETRY_ENDPOINT:-}" ]; then
  "$PB" -c "Add :FilewiseTelemetryEndpoint string $FILEWISE_TELEMETRY_ENDPOINT" "$PLIST_FILE"
fi
if [ -n "${FILEWISE_OPTIN_ENDPOINT:-}" ]; then
  "$PB" -c "Add :FilewiseOptInEndpoint string $FILEWISE_OPTIN_ENDPOINT" "$PLIST_FILE"
fi

echo "▶ 5/7 SDK 标记矫正"
# swift build 默认把 Mach-O 的 LC_BUILD_VERSION sdk 写成部署目标（14.0）而不是真实 SDK。
# 系统框架按这个标记切换新旧行为：标成 14.0 时，SwiftUI 在较新的 macOS 上「窗口全关后点程序坞图标」不会重开窗口。
# 这里把可执行文件改回真实 SDK。必须排在签名之前。
REAL_SDK="$(xcrun --sdk macosx --show-sdk-version)"
for BIN in "$APP/Contents/MacOS/Guiwei" "$APP/Contents/Resources/fw" "$APP/Contents/Resources/filewise-mcp"; do
  [ -f "$BIN" ] || continue
  vtool -set-build-version macos 14.0 "$REAL_SDK" -replace -output "$BIN.stamped" "$BIN" 2>&1 | grep -v "warning" || true
  cat "$BIN.stamped" > "$BIN" && rm -f "$BIN.stamped"
done

echo "▶ 6/7 签名"
xattr -cr "$APP"
SIGN_ID="${CODESIGN_IDENTITY:--}"
sign() { codesign --force --sign "$SIGN_ID" "$1"; }
# 由内向外：先 llama 与 Sparkle 的内部组件，再框架，最后整个 App
sign "$APP/Contents/Frameworks/llama.framework/Versions/A/llama"
sign "$APP/Contents/Frameworks/llama.framework"
SP="$APP/Contents/Frameworks/Sparkle.framework"
for part in "Versions/B/XPCServices/Installer.xpc" "Versions/B/XPCServices/Downloader.xpc" \
            "Versions/B/Autoupdate" "Versions/B/Updater.app" "Versions/B/Sparkle"; do
  [ -e "$SP/$part" ] && sign "$SP/$part"
done
sign "$SP"
for RES_EXE in "$APP/Contents/Resources/fw" "$APP/Contents/Resources/filewise-mcp"; do
  [ -f "$RES_EXE" ] && sign "$RES_EXE"
done
sign "$APP"

echo "▶ 7/7 校验签名"
codesign --verify --deep --strict "$APP"
if [ "$SIGN_ID" = "-" ]; then
  echo "  已用 ad-hoc 签名。每次重新构建后，系统权限（完全磁盘访问等）需要重新授权。"
fi

echo "✓ 完成：$APP"
