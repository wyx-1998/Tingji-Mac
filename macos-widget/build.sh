#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_NAME="伢记"
BUNDLE_ID="local.yaji.meeting"
BUILD_DIR="$SCRIPT_DIR/build"
APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"

# 日常安装、复用签名、保护正在运行的应用均由同一安装程序处理。
if [[ $# == 0 ]]; then
  python="$PROJECT_DIR/.venv/bin/python"
  [[ -x "$python" ]] || python=python3
  exec "$python" -I -B "$SCRIPT_DIR/install.py" --source
fi
# 以下入口仅构建临时模板，绝不安装到用户目录。
[[ $# == 1 && ( "$1" == --source-template || "$1" == --portable-template ) ]] || exit 2
ARCH="$(uname -m)"
echo "[1/4] 准备构建桌面组件..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

echo "[2/4] 编译原生 Swift 应用..."
if [ "$ARCH" = "arm64" ]; then
  SWIFT_TARGET="arm64-apple-macos13.0"
else
  SWIFT_TARGET="x86_64-apple-macos13.0"
fi
swiftc -O \
  -target "$SWIFT_TARGET" \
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
  <string>${BUNDLE_ID}</string>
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
  <string>伢记需要使用麦克风进行本机离线实时语音转写。</string>
  <key>NSScreenCaptureUsageDescription</key>
  <string>伢记需要捕获系统音频以实时转录腾讯会议中对方的发言声音（不会保存任何屏幕画面）。</string>
  <key>NSAudioCaptureUsageDescription</key>
  <string>伢记需要捕获系统音频以实时转录会议中对方的发言声音。</string>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
  </dict>
</dict>
</plist>
EOF

if [[ "$1" == --portable-template ]]; then
  /usr/bin/plutil -insert YajiStandalone -bool true "$CONTENTS/Info.plist"
else
  /usr/bin/plutil -insert TingjiProjectDir -string "$PROJECT_DIR" "$CONTENTS/Info.plist"
fi
# 安装前校验模板完整性，只有通过校验的模板才可使用本机证书签名。
/usr/bin/codesign --force --sign - "$APP_BUNDLE"
/usr/bin/codesign --verify --strict --deep "$APP_BUNDLE"
