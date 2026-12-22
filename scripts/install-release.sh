#!/usr/bin/env bash
# Installs a downloaded release (prebuilt app + driver in this folder).
set -euo pipefail
cd "$(dirname "$0")"

APP="Mac Voice Isolator.app"
DRIVER="VoiceIsolator.driver"
[[ -d "$APP" && -d "$DRIVER" ]] || { echo "Run this from the unzipped release folder."; exit 1; }
[[ "$(uname -m)" == "arm64" ]] || { echo "This build is for Apple Silicon Macs."; exit 1; }
codesign --verify --deep --strict "$APP"
codesign --verify --deep --strict "$DRIVER"

# Downloaded files are quarantined; these are ad-hoc signed, not notarized.
xattr -dr com.apple.quarantine "$APP" "$DRIVER" 2>/dev/null || true

echo "==> Installing driver to /Library/Audio/Plug-Ins/HAL (admin password needed)"
sudo rm -rf "/Library/Audio/Plug-Ins/HAL/$DRIVER"
sudo cp -R "$DRIVER" /Library/Audio/Plug-Ins/HAL/
sudo chown -R root:wheel "/Library/Audio/Plug-Ins/HAL/$DRIVER"
echo "==> Restarting the audio system (sound drops out for a second)"
sudo killall coreaudiod || true
sleep 2

echo "==> Installing app to /Applications"
osascript -e 'quit app "Mac Voice Isolator"' >/dev/null 2>&1 || true
osascript -e 'quit app "Voice Isolator"' >/dev/null 2>&1 || true
rm -rf "/Applications/Voice Isolator.app"   # name used before v1.0
rm -rf "/Applications/$APP"
cp -R "$APP" /Applications/
open "/Applications/$APP"

echo
echo "安装完成。在菜单栏录入声音或使用已有样本，"
echo "然后在微信输入法中选择 Voice Isolator Microphone。"
echo
echo "To uninstall later (app, virtual mic driver and voice sample), run:"
echo "  \"$PWD/uninstall.sh\""
echo "Keep this folder for that, or download the release zip again."
