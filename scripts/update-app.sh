#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_SRC="$ROOT_DIR/build/DisplayVolume.app"
APP_DEST="/Applications/DisplayVolume.app"
TARGET_USER="${SUDO_USER:-$(id -un)}"

if [[ ! -d "$APP_SRC" ]]; then
    "$ROOT_DIR/scripts/build.sh"
fi

echo "==> Stopping DisplayVolume.app..."
osascript -e 'tell application "DisplayVolume" to quit' 2>/dev/null || true
pkill -TERM -x DisplayVolume 2>/dev/null || true
sleep 0.5

echo "==> Updating $APP_DEST..."
if [[ -w "/Applications" && ( ! -e "$APP_DEST" || -w "$APP_DEST/Contents" ) ]]; then
    rm -rf "$APP_DEST"
    cp -R "$APP_SRC" "$APP_DEST"
    xattr -cr "$APP_DEST" 2>/dev/null || true
    touch "$APP_DEST"
else
    echo "    (现有应用属主为 root，需要管理员权限覆盖并修复权限)"
    sudo rm -rf "$APP_DEST"
    sudo cp -R "$APP_SRC" "$APP_DEST"
    sudo chown -R "$TARGET_USER:staff" "$APP_DEST"
    sudo xattr -cr "$APP_DEST" 2>/dev/null || true
    touch "$APP_DEST"
fi

echo "==> Cleaning up build copy to avoid duplicate app in Spotlight/Apps..."
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$LSREG" ]]; then
    "$LSREG" -u "$APP_SRC" 2>/dev/null || true
fi
rm -rf "$ROOT_DIR/build"
if [[ -x "$LSREG" ]]; then
    "$LSREG" -f "$APP_DEST" 2>/dev/null || true
fi

echo "==> Relaunching DisplayVolume.app..."
open "$APP_DEST"
echo "✅ DisplayVolume.app 已更新完成！"
