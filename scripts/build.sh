#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
ARCH="$(uname -m)"

DEV_DIR="$(xcode-select -p)"
if [[ -d "$DEV_DIR/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk" ]]; then
    SDK_PATH="$DEV_DIR/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
else
    SDK_PATH="$(xcrun --show-sdk-path)"
fi

echo "==> Building DisplayVolume for $ARCH (SDK: $SDK_PATH)"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR/obj"

# ------------------------------------------------------------------
# 1. Build CoreAudio HAL AudioServerPlugIn (DisplayVolume.driver)
# ------------------------------------------------------------------
DRIVER_BUNDLE="$BUILD_DIR/DisplayVolume.driver"
mkdir -p "$DRIVER_BUNDLE/Contents/MacOS"

echo "==> Compiling CoreAudio HAL driver..."
clang -arch "$ARCH" -isysroot "$SDK_PATH" -O2 -Wall -Wextra -Werror -Wno-unknown-attributes \
    -bundle \
    -mmacosx-version-min=13.0 \
    -framework CoreFoundation \
    -framework CoreAudio \
    "$ROOT_DIR/Driver/DisplayVolumeDriver.c" \
    -o "$DRIVER_BUNDLE/Contents/MacOS/DisplayVolume"

cp "$ROOT_DIR/Driver/Info.plist" "$DRIVER_BUNDLE/Contents/Info.plist"
codesign --force --deep --sign - "$DRIVER_BUNDLE"

# ------------------------------------------------------------------
# 2. Build Menu Bar Companion App (DisplayVolume.app)
# ------------------------------------------------------------------
APP_BUNDLE="$BUILD_DIR/DisplayVolume.app"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

echo "==> Compiling real-time audio forwarder (C)..."
clang -arch "$ARCH" -isysroot "$SDK_PATH" -O2 -Wall -Wextra -Werror -Wno-unknown-attributes \
    -mmacosx-version-min=13.0 \
    -c "$ROOT_DIR/App/AudioEngineCore.c" \
    -o "$BUILD_DIR/obj/AudioEngineCore.o"

echo "==> Compiling companion menu bar app (Swift)..."
mkdir -p "$BUILD_DIR/module-cache"
swiftc -target "${ARCH}-apple-macosx13.0" -sdk "$SDK_PATH" -O \
    -module-cache-path "$BUILD_DIR/module-cache" \
    -import-objc-header "$ROOT_DIR/App/BridgingHeader.h" \
    -framework AppKit \
    -framework CoreAudio \
    -framework AudioToolbox \
    "$ROOT_DIR/App/AudioDeviceManager.swift" \
    "$ROOT_DIR/App/AppDelegate.swift" \
    "$ROOT_DIR/App/main.swift" \
    "$BUILD_DIR/obj/AudioEngineCore.o" \
    -o "$APP_BUNDLE/Contents/MacOS/DisplayVolume"

cp "$ROOT_DIR/App/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
if [[ -f "$ROOT_DIR/App/Resources/AppIcon.icns" ]]; then
    cp "$ROOT_DIR/App/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi
codesign --force --deep --sign - "$APP_BUNDLE"

echo ""
echo "✅ Build succeeded!"
echo "   Driver: $DRIVER_BUNDLE"
echo "   App:    $APP_BUNDLE"
