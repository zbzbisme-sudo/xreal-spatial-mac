#!/bin/zsh
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="XrealSpatial.app"
DIST_DIR="dist"
STAGE_DIR="$DIST_DIR/dmg-staging"
DMG_PATH="$DIST_DIR/XREAL-Spatial-2.1.dmg"

rm -rf "$APP_NAME" "$DIST_DIR"
mkdir -p "$APP_NAME/Contents/MacOS" "$APP_NAME/Contents/Resources" "$STAGE_DIR"

cp Resources/Info.plist "$APP_NAME/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP_NAME/Contents/Resources/AppIcon.icns"

echo "Compiling Release binary..."
swiftc -O \
    -import-objc-header Resources/CGVirtualDisplayBridge.h \
    Sources/HeadTracker.swift \
    Sources/XrealHardware.swift \
    Sources/DisplayTopology.swift \
    Sources/ContentCapturer.swift \
    Sources/SpatialRenderer.swift \
    Sources/GlobalHotkeys.swift \
    Sources/AppController.swift \
    -o "$APP_NAME/Contents/MacOS/XrealSpatial" \
    -Xlinker -dead_strip \
    -framework Cocoa \
    -framework IOKit \
    -framework Metal \
    -framework QuartzCore \
    -framework ScreenCaptureKit \
    -framework CoreVideo \
    -framework Carbon

# Prefer real Apple Development certificate so macOS TCC binds to TeamID + BundleID instead of fragile ad-hoc cdhash!
CERT_HASH=$(security find-identity -v -p codesigning | awk '/Apple Development:/ {print $2; exit}')
if [[ -n "$CERT_HASH" ]]; then
    echo "Signing with Apple Development certificate ($CERT_HASH)..."
    codesign --force --deep --sign "$CERT_HASH" --identifier "com.antigravity.xreal-spatial" "$APP_NAME"
else
    echo "Signing ad-hoc..."
    codesign --force --deep --sign - --identifier "com.antigravity.xreal-spatial" "$APP_NAME"
fi

# Package DMG installer
cp -R "$APP_NAME" "$STAGE_DIR/$APP_NAME"
ln -s /Applications "$STAGE_DIR/Applications"

echo "Packaging DMG installer..."
hdiutil create \
    -volname "XREAL 空间巨幕" \
    -srcfolder "$STAGE_DIR" \
    -ov \
    -format UDZO \
    "$DMG_PATH" >/dev/null

rm -rf "$STAGE_DIR"
echo "Signed Designated Requirement:"
codesign -d -r- "$APP_NAME" 2>&1
