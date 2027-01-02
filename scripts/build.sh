#!/bin/zsh
# Builds SyncPod and packages it as a signed app: build/SyncPod.app
# macOS only grants access to the sound to an app that explains why (Info.plist).
set -e
cd "${0:A:h}/.."
app=build/SyncPod.app
swift build -c release --product SyncPod
mkdir -p $app/Contents/MacOS $app/Contents/Resources
# The icon comes from Icon Composer. Compiled, it follows the style chosen on the Mac: light, dark, clear or tinted.
# Full paths: actool runs in a background process, which may have started in another folder.
xcrun actool $PWD/Resources/SyncPod.icon --compile $PWD/$app/Contents/Resources --app-icon SyncPod --platform macosx \
  --target-device mac --minimum-deployment-target 26.0 --optimization space --errors --warnings \
  --output-format human-readable-text --output-partial-info-plist $PWD/build/icon.plist
cp -R Resources/*.lproj $app/Contents/Resources/  # macOS picks the user's language there, or English
rm -f $app/Contents/MacOS/SyncPod  # don't overwrite a running app
cp "$(swift build -c release --show-bin-path)/SyncPod" $app/Contents/MacOS/SyncPod
# SwiftPM records the oldest supported version as the SDK version, and macOS would give the app that version's style.
# We record the real one, as Xcode does.
xcrun vtool -set-build-version macos 26.0 $(xcrun --show-sdk-version) -replace -output $app/Contents/MacOS/SyncPod $app/Contents/MacOS/SyncPod 2>/dev/null
cat > $app/Contents/Info.plist <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.syncpod</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleName</key><string>SyncPod</string>
  <key>CFBundleExecutable</key><string>SyncPod</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.4</string>
  <key>CFBundleVersion</key><string>0.4</string>
  <key>CFBundleIconFile</key><string>SyncPod</string>
  <key>CFBundleIconName</key><string>SyncPod</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAudioCaptureUsageDescription</key><string>SyncPod captures your Mac's sound to send it to your HomePods.</string>
  <key>NSLocalNetworkUsageDescription</key><string>SyncPod looks for your HomePods and sends them the sound.</string>
  <key>NSBonjourServices</key><array><string>_raop._tcp</string><string>_airplay._tcp</string></array>
</dict></plist>
P
identity=$(security find-identity -v -p codesigning | awk '/Apple Development/{print $2; exit}')
codesign --force --sign "${identity:--}" $app
echo "Ready: $app"
