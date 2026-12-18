#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
HAL_DIR="/Library/Audio/Plug-Ins/HAL"
DRIVER_DEST="$HAL_DIR/DisplayVolume.driver"
APP_DEST="/Applications/DisplayVolume.app"

if [[ ! -d "$BUILD_DIR/DisplayVolume.driver" || ! -d "$BUILD_DIR/DisplayVolume.app" ]]; then
    "$ROOT_DIR/scripts/build.sh"
fi

echo "==> Stopping existing DisplayVolume.app (if running)..."
osascript -e 'tell application "DisplayVolume" to quit' 2>/dev/null || true
pkill -TERM -x DisplayVolume 2>/dev/null || true
sleep 0.5

echo "==> Installing HAL driver to $DRIVER_DEST (requires sudo)..."
sudo rm -rf "$DRIVER_DEST"
sudo cp -R "$BUILD_DIR/DisplayVolume.driver" "$DRIVER_DEST"
sudo chown -R root:wheel "$DRIVER_DEST"
sudo chmod -R a+rX "$DRIVER_DEST"
sudo xattr -cr "$DRIVER_DEST" 2>/dev/null || true

echo "==> Restarting coreaudiod..."
sudo launchctl kickstart -kp system/com.apple.audio.coreaudiod 2>/dev/null || sudo killall coreaudiod 2>/dev/null || true
sleep 1.5

echo "==> Installing DisplayVolume.app to $APP_DEST..."
TARGET_USER="${SUDO_USER:-$(id -un)}"
if [[ -w "/Applications" && ( ! -e "$APP_DEST" || -w "$APP_DEST/Contents" ) && "$(id -u)" -ne 0 ]]; then
    rm -rf "$APP_DEST"
    cp -R "$BUILD_DIR/DisplayVolume.app" "$APP_DEST"
    xattr -cr "$APP_DEST" 2>/dev/null || true
    touch "$APP_DEST"
else
    sudo rm -rf "$APP_DEST"
    sudo cp -R "$BUILD_DIR/DisplayVolume.app" "$APP_DEST"
    sudo chown -R "$TARGET_USER:staff" "$APP_DEST"
    sudo xattr -cr "$APP_DEST" 2>/dev/null || true
    touch "$APP_DEST"
fi

echo "==> Cleaning up build copy to avoid duplicate app in Spotlight/Apps..."
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$LSREG" ]]; then
    "$LSREG" -u "$BUILD_DIR/DisplayVolume.app" 2>/dev/null || true
fi
rm -rf "$BUILD_DIR"
if [[ -x "$LSREG" ]]; then
    "$LSREG" -f "$APP_DEST" 2>/dev/null || true
fi

echo "==> Launching DisplayVolume.app..."
open "$APP_DEST"

echo ""
echo "✅ 安装完成！请查看顶部菜单栏图标。"
echo "   当你连接外接显示器（HDMI / DisplayPort / USB-C）时，DisplayVolume 会自动接管并解锁系统原生音量滑块与键盘音量键。"
