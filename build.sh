#!/usr/bin/env bash
# build.sh — single-file SwiftUI compile + .app bundle wrap.
#
# Output: ./build/LMStudioGlass.app
#
# Run with:   ./build.sh
# Install to /Applications:  ./build.sh && cp -R build/LMStudioGlass.app /Applications/

set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE"

OUT="build"
APP="$OUT/LMStudioGlass.app"
BIN_DIR="$APP/Contents/MacOS"
RES_DIR="$APP/Contents/Resources"
PLIST="$APP/Contents/Info.plist"

rm -rf "$OUT"
mkdir -p "$BIN_DIR" "$RES_DIR"

echo "==> compiling LMStudioGlass.swift"
swiftc \
  LMStudioGlass.swift \
  -o "$BIN_DIR/LMStudioGlass" \
  -target arm64-apple-macos14.0 \
  -parse-as-library \
  -O

echo "==> writing Info.plist"
cat > "$PLIST" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>LMStudio Glass</string>
  <key>CFBundleDisplayName</key>
  <string>LMStudio Glass</string>
  <key>CFBundleIdentifier</key>
  <string>place.icomb.lmstudio-glass</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleExecutable</key>
  <string>LMStudioGlass</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
  </dict>
</dict>
</plist>
PLIST

echo "==> ad-hoc codesign (no signing identity required for personal use)"
codesign --force --deep --sign - "$APP" 2>&1 | sed 's/^/    /' || true

echo
echo "Built: $APP"
echo "Run:   open $APP"
echo "Install: cp -R $APP /Applications/"
