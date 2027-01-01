#!/bin/zsh
# Builds SyncPod and installs it in Applications, replacing the previous version. Settings are kept.
set -e
cd "${0:A:h}/.."
app=/Applications/SyncPod.app
pgrep -x SyncPod >/dev/null && { echo "SyncPod is open: click Quit first."; exit 1; }
if [[ -e $app ]]; then  # only replace our own app
  [[ $(defaults read $app/Contents/Info CFBundleIdentifier 2>/dev/null) == local.syncpod ]] || { echo "$app is another app: leaving it alone."; exit 1; }
fi
scripts/build.sh
rm -rf /Applications/SyncPod.app
ditto build/SyncPod.app $app
codesign --verify --strict $app
echo "Installed: $app"
