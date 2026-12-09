#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_DIR="${1:-$REPO_DIR/build}"
APP_BUNDLE="$OUT_DIR/Cambro.app"
SCRATCH_DIR="${CAMBRO_SWIFT_SCRATCH:-/tmp/cambro-swift-build}"
MOD_CACHE="${CLANG_MODULE_CACHE_PATH:-/tmp/cambro-clang-modcache}"
SWIFT_MOD_CACHE="${CAMBRO_SWIFT_MODCACHE:-/tmp/cambro-swift-modcache}"

echo "Building CambroMacApp & cambro CLI (release)..."
CLANG_MODULE_CACHE_PATH="$MOD_CACHE" \
  xcrun swift build --disable-sandbox \
  --package-path "$REPO_DIR" \
  --scratch-path "$SCRATCH_DIR" \
  -Xswiftc -module-cache-path -Xswiftc "$SWIFT_MOD_CACHE" \
  -c release --product CambroMacApp

CLANG_MODULE_CACHE_PATH="$MOD_CACHE" \
  xcrun swift build --disable-sandbox \
  --package-path "$REPO_DIR" \
  --scratch-path "$SCRATCH_DIR" \
  -Xswiftc -module-cache-path -Xswiftc "$SWIFT_MOD_CACHE" \
  -c release --product cambro

BIN_DIR="$(CLANG_MODULE_CACHE_PATH="$MOD_CACHE" xcrun swift build --disable-sandbox --package-path "$REPO_DIR" --scratch-path "$SCRATCH_DIR" -c release --show-bin-path)"

bash "$SCRIPT_DIR/codesign_local_app.sh" preflight "$APP_BUNDLE"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BIN_DIR/CambroMacApp" "$APP_BUNDLE/Contents/MacOS/CambroMacApp"
cp "$BIN_DIR/cambro" "$APP_BUNDLE/Contents/MacOS/cambro"
chmod +x "$APP_BUNDLE/Contents/MacOS/CambroMacApp" "$APP_BUNDLE/Contents/MacOS/cambro"

echo "Generating AppIcon.icns..."
bash "$SCRIPT_DIR/make_icns.sh" "$APP_BUNDLE/Contents/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources"

cat > "$APP_BUNDLE/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>CambroMacApp</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.cambro.app</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Cambro</string>
  <key>CFBundleDisplayName</key>
  <string>Cambro</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>27.2</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>NSScreenCaptureUsageDescription</key>
  <string>Cambro captures displays, windows, and screen regions along with system audio using ScreenCaptureKit.</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>Cambro records isolated or mixed microphone commentary tracks during screen recordings.</string>
  <key>NSCameraUsageDescription</key>
  <string>Cambro composites Mac and iPhone Continuity Camera feeds into multi-source scenes.</string>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>Cambro generates local on-device .srt and .vtt captions using the Apple Neural Engine.</string>
  <key>NSLocalNetworkUsageDescription</key>
  <string>Cambro pairs with the iOS companion remote deck over _cambro._tcp on your local network.</string>
  <key>NSBonjourServices</key>
  <array>
    <string>_cambro._tcp</string>
  </array>
</dict>
</plist>
PLIST

bash "$SCRIPT_DIR/codesign_local_app.sh" sign "$APP_BUNDLE"

echo "Packaged: $APP_BUNDLE"
echo "CLI binary: $APP_BUNDLE/Contents/MacOS/cambro"
