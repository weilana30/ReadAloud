#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/ReadAloud.app"
CONTENTS="$APP/Contents"
SIGN_NAME="ReadAloud Local Signing"

# Add more frameworks here as needed (e.g. -framework AVFoundation).
FRAMEWORKS=(-framework SwiftUI -framework AppKit -framework AVFoundation -framework NaturalLanguage -framework ScreenCaptureKit -framework Vision -framework CoreGraphics -framework ServiceManagement)

rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS"

MODULE_CACHE="${TMPDIR:-/tmp}/readaloud-swift-modules"
mkdir -p "$MODULE_CACHE"
swiftc -O -parse-as-library -target arm64-apple-macos14.0 \
  -module-cache-path "$MODULE_CACHE" \
  "$ROOT"/Sources/*.swift "${FRAMEWORKS[@]}" \
  -o "$CONTENTS/MacOS/ReadAloud"

cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>ReadAloud</string>
  <key>CFBundleIdentifier</key><string>com.andrewweiland.readaloud</string>
  <key>CFBundleName</key><string>Read Aloud</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST

if security find-identity -v -p codesigning | grep -q "\"$SIGN_NAME\""; then
  codesign --force --deep -s "$SIGN_NAME" "$APP"
else
  codesign --force --deep -s - "$APP"
fi
codesign --verify --strict "$APP"
echo "Built $APP"
