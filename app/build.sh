#!/usr/bin/env bash
# Build a portable Kindle Screen menu-bar app bundle. No installation or replacement is performed.
set -euo pipefail

APP_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$APP_DIR/.." && pwd)"
cd "$APP_DIR"

APP="KindleDisplay.app"
BUNDLE="$APP/Contents"
MACOS_DIR="$BUNDLE/MacOS"
RESOURCES_DIR="$BUNDLE/Resources"
BINARY="$MACOS_DIR/KindleDisplay"
PLIST="$BUNDLE/Info.plist"

echo "==> Creating bundle structure..."
mkdir -p "$MACOS_DIR"
mkdir -p "$RESOURCES_DIR"
mkdir -p ".module-cache"
RUNTIME_DIR="$RESOURCES_DIR/Kindle"
mkdir -p "$RUNTIME_DIR"

# Always refresh Info.plist
cp -f Info.plist "$PLIST"

for dir in bin dash vd web screensaver; do
    rm -rf "$RUNTIME_DIR/$dir"
    cp -R "$PROJECT_ROOT/$dir" "$RUNTIME_DIR/$dir"
done
mkdir -p "$RUNTIME_DIR/wallpapers"

echo "==> Compiling the virtual display helper..."
/usr/bin/clang -O2 -fobjc-arc -arch arm64 -mmacosx-version-min=14.0 \
    -framework Foundation -framework AppKit -framework CoreGraphics -framework ImageIO \
    -framework ScreenCaptureKit -framework ApplicationServices \
    "$PROJECT_ROOT/vd/kindle_vd.m" -o "$RUNTIME_DIR/vd/kindle_vd"

echo "==> Compiling KindleDisplay (Swift + SwiftUI + AppKit)..."
swiftc \
    -O \
    -swift-version 5 \
    -parse-as-library \
    -target arm64-apple-macosx14.0 \
    -module-cache-path ".module-cache" \
    -framework AppKit \
    -framework SwiftUI \
    -framework Foundation \
    -framework CoreGraphics \
    -framework ApplicationServices \
    AppDelegate.swift \
    -o "$BINARY"

echo "==> Signing application bundle..."
codesign --force --deep -s - "$APP"

echo "✓ Build complete: $APP_DIR/$APP"
