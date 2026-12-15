#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_NAME="听记挂件"
BUILD_DIR="$SCRIPT_DIR/build"
APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"

echo "[1/4] 清理旧构建产物..."
rm -rf "$BUILD_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

echo "[2/4] 编译原生 Swift 应用..."
swiftc -O \
  -framework Cocoa \
  -framework SwiftUI \
  -framework Combine \
  -framework WebKit \
  -framework AVFoundation \
  -framework CoreMedia \
  -framework ScreenCaptureKit \
  "$SCRIPT_DIR/NativeAudioCapturer.swift" \
  "$SCRIPT_DIR/TingjiWidget.swift" \
  -o "$MACOS_DIR/TingjiWidget"

echo "[3/4] 生成应用图标 (.icns)..."
ICON_PNG="$BUILD_DIR/icon_1024.png"
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"
swift "$SCRIPT_DIR/gen_icon.swift" "$ICON_PNG"

for sz in 16 32 128 256 512; do
  sips -z "$sz" "$sz" "$ICON_PNG" --out "$ICONSET_DIR/icon_${sz}x${sz}.png" >/dev/null
  dbl=$((sz * 2))
  sips -z "$dbl" "$dbl" "$ICON_PNG" --out "$ICONSET_DIR/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"
rm -rf "$ICONSET_DIR" "$ICON_PNG"

echo "[4/4] 写入 Info.plist 并进行本地签名..."
cat > "$CONTENTS/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleExecutable</key>
  <string>TingjiWidget</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>local.tingji.widget</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${APP_NAME}</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>听记需要使用麦克风进行本机离线实时语音转写。</string>
  <key>NSScreenCaptureUsageDescription</key>
  <string>听记需要捕获系统音频以实时转录腾讯会议中对方的发言声音（不会保存任何屏幕画面）。</string>
  <key>NSAudioCaptureUsageDescription</key>
  <string>听记需要捕获系统音频以实时转录会议中对方的发言声音。</string>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
  </dict>
  <key>TingjiProjectDir</key>
  <string>${PROJECT_DIR}</string>
</dict>
</plist>
EOF

# 本地 ad-hoc 签名，减少系统安全拦截
codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true

# 安装到 /Applications（若无权限则安装到 ~/Applications）
INSTALL_DIR="/Applications"
if [ ! -w "$INSTALL_DIR" ]; then
  INSTALL_DIR="$HOME/Applications"
  mkdir -p "$INSTALL_DIR"
fi

rm -rf "$INSTALL_DIR/${APP_NAME}.app"
cp -R "$APP_BUNDLE" "$INSTALL_DIR/${APP_NAME}.app"

echo "构建并安装完成："
echo "  构建副本: $APP_BUNDLE"
echo "  已安装至: $INSTALL_DIR/${APP_NAME}.app"
