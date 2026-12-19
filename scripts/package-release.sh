#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PLIST_VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$ROOT_DIR/App/Info.plist" 2>/dev/null || echo "1.0.1")"
VERSION="${1:-v${PLIST_VER}}"
STAGE_ROOT="/tmp/displayvolume-release-$$"
STAGE_DIR="$STAGE_ROOT/DisplayVolume-${VERSION}"
OUT_ZIP="/tmp/DisplayVolume-${VERSION}-macos-universal.zip"

DEV_DIR="$(xcode-select -p)"
if [[ -d "$DEV_DIR/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk" ]]; then
    SDK_PATH="$DEV_DIR/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
else
    SDK_PATH="$(xcrun --show-sdk-path)"
fi

trap 'rm -rf "$STAGE_ROOT"' EXIT
rm -rf "$STAGE_ROOT" "$OUT_ZIP"
mkdir -p "$STAGE_DIR/DisplayVolume.driver/Contents/MacOS"
mkdir -p "$STAGE_DIR/DisplayVolume.app/Contents/MacOS"
mkdir -p "$STAGE_DIR/DisplayVolume.app/Contents/Resources"
mkdir -p "$STAGE_ROOT/obj" "$STAGE_ROOT/module-cache"

echo "==> Building Universal (arm64 + x86_64) Release $VERSION (SDK: $SDK_PATH)"

# 1. Universal CoreAudio HAL driver
for ARCH in arm64 x86_64; do
    echo "    Compiling driver ($ARCH)..."
    clang -arch "$ARCH" -isysroot "$SDK_PATH" -O2 -Wall -Wextra -Werror -Wno-unknown-attributes \
        -bundle \
        -mmacosx-version-min=13.0 \
        -framework CoreFoundation \
        -framework CoreAudio \
        "$ROOT_DIR/Driver/DisplayVolumeDriver.c" \
        -o "$STAGE_ROOT/obj/driver-$ARCH"
done

lipo -create \
    "$STAGE_ROOT/obj/driver-arm64" \
    "$STAGE_ROOT/obj/driver-x86_64" \
    -output "$STAGE_DIR/DisplayVolume.driver/Contents/MacOS/DisplayVolume"

cp "$ROOT_DIR/Driver/Info.plist" "$STAGE_DIR/DisplayVolume.driver/Contents/Info.plist"
codesign --force --deep --sign - "$STAGE_DIR/DisplayVolume.driver"

# 2. Universal Companion App
for ARCH in arm64 x86_64; do
    echo "    Compiling app ($ARCH)..."
    clang -arch "$ARCH" -isysroot "$SDK_PATH" -O2 -Wall -Wextra -Werror -Wno-unknown-attributes \
        -mmacosx-version-min=13.0 \
        -c "$ROOT_DIR/App/AudioEngineCore.c" \
        -o "$STAGE_ROOT/obj/AudioEngineCore-$ARCH.o"

    swiftc -target "${ARCH}-apple-macosx13.0" -sdk "$SDK_PATH" -O \
        -module-cache-path "$STAGE_ROOT/module-cache" \
        -import-objc-header "$ROOT_DIR/App/BridgingHeader.h" \
        -framework AppKit \
        -framework CoreAudio \
        -framework AudioToolbox \
        "$ROOT_DIR/App/AudioDeviceManager.swift" \
        "$ROOT_DIR/App/AppDelegate.swift" \
        "$ROOT_DIR/App/main.swift" \
        "$STAGE_ROOT/obj/AudioEngineCore-$ARCH.o" \
        -o "$STAGE_ROOT/obj/app-$ARCH"
done

lipo -create \
    "$STAGE_ROOT/obj/app-arm64" \
    "$STAGE_ROOT/obj/app-x86_64" \
    -output "$STAGE_DIR/DisplayVolume.app/Contents/MacOS/DisplayVolume"

cp "$ROOT_DIR/App/Info.plist" "$STAGE_DIR/DisplayVolume.app/Contents/Info.plist"
cp "$ROOT_DIR/App/Resources/AppIcon.icns" "$STAGE_DIR/DisplayVolume.app/Contents/Resources/AppIcon.icns"
codesign --force --deep --sign - "$STAGE_DIR/DisplayVolume.app"

# 3. Standalone install / uninstall scripts for prebuilt release archive
cat > "$STAGE_DIR/install.sh" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
HAL_DIR="/Library/Audio/Plug-Ins/HAL"
DRIVER_DEST="$HAL_DIR/DisplayVolume.driver"
APP_DEST="/Applications/DisplayVolume.app"
TARGET_USER="${SUDO_USER:-$(id -un)}"

echo "==> Stopping existing DisplayVolume.app (if running)..."
osascript -e 'tell application "DisplayVolume" to quit' 2>/dev/null || true
pkill -TERM -x DisplayVolume 2>/dev/null || true
sleep 0.5

echo "==> Installing DisplayVolume.driver to $DRIVER_DEST (requires sudo)..."
sudo rm -rf "$DRIVER_DEST"
sudo cp -R "$DIR/DisplayVolume.driver" "$DRIVER_DEST"
sudo chown -R root:wheel "$DRIVER_DEST"
sudo chmod -R a+rX "$DRIVER_DEST"
sudo xattr -cr "$DRIVER_DEST" 2>/dev/null || true

echo "==> Restarting coreaudiod..."
sudo launchctl kickstart -kp system/com.apple.audio.coreaudiod 2>/dev/null || sudo killall coreaudiod 2>/dev/null || true
sleep 1.5

echo "==> Installing DisplayVolume.app to $APP_DEST..."
if [[ -w "/Applications" && ( ! -e "$APP_DEST" || -w "$APP_DEST/Contents" ) && "$(id -u)" -ne 0 ]]; then
    rm -rf "$APP_DEST"
    cp -R "$DIR/DisplayVolume.app" "$APP_DEST"
    xattr -cr "$APP_DEST" 2>/dev/null || true
    touch "$APP_DEST"
else
    sudo rm -rf "$APP_DEST"
    sudo cp -R "$DIR/DisplayVolume.app" "$APP_DEST"
    sudo chown -R "$TARGET_USER:staff" "$APP_DEST"
    sudo xattr -cr "$APP_DEST" 2>/dev/null || true
    touch "$APP_DEST"
fi

echo "==> Launching DisplayVolume.app..."
open "$APP_DEST"
echo ""
echo "✅ DisplayVolume 安装完成！请查看顶部菜单栏图标。"
EOF
chmod +x "$STAGE_DIR/install.sh"

cp "$ROOT_DIR/scripts/uninstall.sh" "$STAGE_DIR/uninstall.sh"
chmod +x "$STAGE_DIR/uninstall.sh"

cp "$ROOT_DIR/README.md" "$STAGE_DIR/README.md"
cp "$ROOT_DIR/README.zh-CN.md" "$STAGE_DIR/README.zh-CN.md"
mkdir -p "$STAGE_DIR/App/Resources"
cp "$ROOT_DIR/App/Resources/AppIconPreview.png" "$STAGE_DIR/App/Resources/AppIconPreview.png"

echo "==> Verifying universal binaries & signatures..."
lipo -info "$STAGE_DIR/DisplayVolume.driver/Contents/MacOS/DisplayVolume"
lipo -info "$STAGE_DIR/DisplayVolume.app/Contents/MacOS/DisplayVolume"
codesign --verify --deep --strict "$STAGE_DIR/DisplayVolume.driver"
codesign --verify --deep --strict "$STAGE_DIR/DisplayVolume.app"

echo "==> Creating archive $OUT_ZIP..."
ditto -c -k --sequesterRsrc --keepParent "$STAGE_DIR" "$OUT_ZIP"
ls -lh "$OUT_ZIP"
shasum -a 256 "$OUT_ZIP"
