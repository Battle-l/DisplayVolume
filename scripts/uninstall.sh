#!/usr/bin/env bash
set -euo pipefail

DRIVER_DEST="/Library/Audio/Plug-Ins/HAL/DisplayVolume.driver"
APP_DEST="/Applications/DisplayVolume.app"
LAUNCH_AGENT="$HOME/Library/LaunchAgents/com.ray.DisplayVolume.plist"

echo "==> Stopping DisplayVolume.app..."
osascript -e 'tell application "DisplayVolume" to quit' 2>/dev/null || true
pkill -TERM -x DisplayVolume 2>/dev/null || true
sleep 0.5

if [[ -f "$LAUNCH_AGENT" ]]; then
    echo "==> Removing LaunchAgent..."
    rm -f "$LAUNCH_AGENT"
fi

if [[ -d "$APP_DEST" ]]; then
    echo "==> Removing $APP_DEST..."
    rm -rf "$APP_DEST" 2>/dev/null || sudo rm -rf "$APP_DEST"
fi

if [[ -d "$DRIVER_DEST" ]]; then
    echo "==> Removing HAL driver $DRIVER_DEST (requires sudo)..."
    sudo rm -rf "$DRIVER_DEST"
    echo "==> Restarting coreaudiod..."
    sudo launchctl kickstart -kp system/com.apple.audio.coreaudiod 2>/dev/null || sudo killall coreaudiod 2>/dev/null || true
fi

echo ""
echo "✅ DisplayVolume 已彻底卸载。"
