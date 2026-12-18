#!/bin/zsh
# 一键构建 WakeDisplay.app 并安装到 /Applications
# Build WakeDisplay.app and install it to /Applications
# 前置 / Requires: xcode-select --install（Xcode Command Line Tools）
set -e
cd "$(dirname "$0")"

VERSION="1.33"
# 公开发布版（CI，SKIP_INSTALL=1）叫 WakeDisplay；装在本机的叫「AI唤醒屏幕」。bundle id、数据目录、wakedisplay:// 都不变
NAME=WakeDisplay
[ -n "$SKIP_INSTALL" ] || { NAME="AI唤醒屏幕"; VERSION="1.33.3"; }
APP="$NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp L10n.bin "$APP/Contents/Resources/L10n.bin"     # 15 languages, compressed (see tools/i18n/gen.py)   # 7 KB, pre-optimised (see tools/icon)

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>NSHumanReadableCopyright</key><string>作者：Jason Hu</string>
  <key>CFBundleIdentifier</key><string>com.jason.wakedisplay</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleExecutable</key><string>WakeDisplay</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleURLTypes</key><array><dict>
    <key>CFBundleURLName</key><string>com.jason.wakedisplay</string>
    <key>CFBundleURLSchemes</key><array><string>wakedisplay</string></array>
  </dict></array>
</dict></plist>
EOF

echo "▶ 编译主程序 / Building app…"
EXTRA=()
[ -n "$LINK_MAP" ] && EXTRA=(-Xlinker -map -Xlinker linkmap.txt)   # CI size analysis
[ -n "$TRACE" ] && EXTRA+=(-D TRACE)                                  # CI startup timing build
[ -z "$SKIP_INSTALL" ] && EXTRA+=(-D LOCAL_GATEWAY)                    # 本机安装版：后台出错另报 AI网关 错误队列（公开版 / CI 不带）
# -Osize: optimise for size · -dead_strip: drop unused code · strip -x: drop local symbols
swiftc -Osize -wmo -enforce-exclusivity=unchecked -Xfrontend -disable-reflection-metadata -import-objc-header CGVirtualDisplay.h main.swift Localization.swift Telemetry.swift Updater.swift Advanced.swift Extras.swift AutoOutdoor.swift McpServer.swift McpKit.swift ReopenHere.swift -o "$APP/Contents/MacOS/WakeDisplay" \
  -Xlinker -dead_strip -Xlinker -dead_strip_dylibs "${EXTRA[@]}" -framework Cocoa -framework Carbon -framework IOKit -framework Metal -framework QuartzCore
strip -x "$APP/Contents/MacOS/WakeDisplay"

# 用钥匙串里固定的开发证书签名：隐私权限按签名记，ad-hoc 每次重新编译 cdhash 都变、权限就丢；没有证书才退回 ad-hoc
SIGN_ID="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development: /{print $2; exit}')}"
xattr -cr "$APP"
if [ -z "$SKIP_INSTALL" ] && [ -x "$HOME/.claude/snippets/app-identity.sh" ]; then "$HOME/.claude/snippets/app-identity.sh" "$APP"; fi   # 作者、后台进程名
codesign --force --timestamp=none --sign "${SIGN_ID:--}" "$APP"   # ad-hoc 签名 / ad-hoc signature

# CI sets SKIP_INSTALL=1 to only build the .app
if [ -n "$SKIP_INSTALL" ]; then echo "✅ Built $APP $VERSION"; exit 0; fi

echo "▶ 安装到 /Applications"
rm -rf "/Applications/$APP"
cp -R "$APP" /Applications/
# Register the app (wakedisplay:// URL scheme) with the system
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/$APP" || true

echo "✅ 完成 / Done ($VERSION)。启动 / Launch:"
echo "   open /Applications/$APP"
