#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/ReadAloud.app"
CONTENTS="$APP/Contents"
SIGN_NAME="ReadAloud Local Signing"

# Add more frameworks here as needed (e.g. -framework AVFoundation).
FRAMEWORKS=(-framework SwiftUI -framework AppKit -framework AVFoundation -framework NaturalLanguage -framework ScreenCaptureKit -framework Vision -framework CoreGraphics -framework ServiceManagement -framework MediaPlayer -framework PDFKit)

rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS"

MODULE_CACHE="${TMPDIR:-/tmp}/readaloud-swift-modules"
mkdir -p "$MODULE_CACHE"
# Optional on-device Kokoro voice: enabled only when scripts/fetch-kokoro.sh has populated Vendor/kokoro.
KOKORO="$ROOT/Vendor/kokoro"
KOKORO_FLAGS=()
if [ -f "$KOKORO/lib/libsherpa-onnx-c-api.dylib" ] && { [ -f "$KOKORO/model/model.onnx" ] || [ -f "$KOKORO/model/model.int8.onnx" ]; }; then
  KOKORO_FLAGS=(-D KOKORO -import-objc-header "$ROOT/Sources/Kokoro/bridge.h" -Xcc -I"$KOKORO/include"
    -L "$KOKORO/lib" -lsherpa-onnx-c-api -Xlinker -rpath -Xlinker @executable_path/../Frameworks)
  echo "Kokoro: enabled"
else
  echo "Kokoro: Vendor/kokoro not found (run scripts/fetch-kokoro.sh to enable); building without it"
fi

swiftc -O -parse-as-library -target arm64-apple-macos14.0 \
  -module-cache-path "$MODULE_CACHE" \
  "$ROOT"/Sources/*.swift "${FRAMEWORKS[@]}" ${KOKORO_FLAGS[@]+"${KOKORO_FLAGS[@]}"} \
  -o "$CONTENTS/MacOS/ReadAloud"

SIGN_ID="-"
if security find-identity -p codesigning | grep -q "\"$SIGN_NAME\""; then SIGN_ID="$SIGN_NAME"; fi
if [ "$SIGN_ID" = "-" ]; then
  echo "Warning: no '$SIGN_NAME' certificate found; this ad-hoc build may lose Screen Recording and Accessibility grants after rebuilds. See README.md: Keep permissions across rebuilds."
fi

if [ ${#KOKORO_FLAGS[@]} -gt 0 ]; then
  mkdir -p "$CONTENTS/Frameworks" "$CONTENTS/Resources/kokoro"
  cp "$KOKORO"/lib/libsherpa-onnx-c-api.dylib "$KOKORO"/lib/libonnxruntime.dylib "$CONTENTS/Frameworks/"
  cp -R "$KOKORO"/model/. "$CONTENTS/Resources/kokoro/"
  # Ship one model only: fp32 (less hiss) when fetched, else int8.
  if [ -f "$KOKORO/model/model.onnx" ]; then rm -f "$CONTENTS/Resources/kokoro/model.int8.onnx"; echo "Kokoro model: fp32"; else echo "Kokoro model: int8 (run scripts/fetch-kokoro.sh for the cleaner fp32 model)"; fi
  # Nested code first, then the app.
  codesign --force -s "$SIGN_ID" "$CONTENTS"/Frameworks/*.dylib
fi

# MLX voice helper (Qwen3 / Phonon): a script, nothing to sign. The Python venv stays outside the bundle (~/ReadAloud/Vendor/mlx-venv).
mkdir -p "$CONTENTS/Resources"
cp "$ROOT/helper/tts_helper.py" "$CONTENTS/Resources/"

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

codesign --force --deep -s "$SIGN_ID" "$APP"
codesign --verify --strict "$APP"
echo "Built $APP"
