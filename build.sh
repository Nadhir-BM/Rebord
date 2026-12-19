#!/bin/bash
# Builds Rebord.app next to this script. Usage: ./build.sh  (then: open Rebord.app)
set -euo pipefail
cd "$(dirname "$0")"
APP="Rebord.app"
VERSION="${VERSION:-$(cat VERSION 2>/dev/null || echo 1.0.0)}"
BUILD="${BUILD:-$(cat BUILD 2>/dev/null || echo 1)}"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -target arm64-apple-macos14.0 -o "$APP/Contents/MacOS/Rebord" Sources/*.swift \
  -framework Cocoa -framework WebKit -framework Carbon -framework Speech -framework AVFoundation \
  -framework CryptoKit -framework Security -framework ServiceManagement -framework EventKit -framework SwiftUI -framework UserNotifications -framework ImageIO -framework UniformTypeIdentifiers 2>&1 | grep -v "^$" || true
[ -x "$APP/Contents/MacOS/Rebord" ] || { echo "Build failed"; exit 1; }

cp -R web "$APP/Contents/Resources/web"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"
cp Resources/DefaultSettings.json "$APP/Contents/Resources/"
for l in Resources/*.lproj; do [ -d "$l" ] && cp -R "$l" "$APP/Contents/Resources/"; done

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Rebord</string>
  <key>CFBundleDisplayName</key><string>Rebord</string>
  <key>CFBundleIdentifier</key><string>app.rebord.mac</string>
  <key>CFBundleExecutable</key><string>Rebord</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD}</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>fr</string></array>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Rebord listens only while you press the mic, to turn your voice into text on your Mac.</string>
  <key>NSRemindersFullAccessUsageDescription</key><string>With iPhone sync on, Rebord keeps each sticky's tasks in its own Reminders list, so you can tick them on your iPhone.</string>
  <key>NSRemindersUsageDescription</key><string>With iPhone sync on, Rebord keeps each sticky's tasks in its own Reminders list, so you can tick them on your iPhone.</string>
  <key>NSAppleEventsUsageDescription</key><string>With iPhone sync on, Rebord keeps your writing in a Rebord folder in Notes, so you can read and edit it on your iPhone.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Rebord turns your voice into text on your Mac. No audio is saved.</string>
</dict></plist>
PLIST

# A fixed identity ("Rebord Signing", made once on this Mac) keeps macOS permissions (Accessibility…)
# from one build to the next; without it, ad-hoc signing (each build looks like a new app to macOS).
SIGN_ID="${SIGN_ID:-$(security find-identity -p codesigning 2>/dev/null | awk '/"Rebord Signing"/ {print $2; exit}')}"
if [ -n "$SIGN_ID" ]; then
  codesign --force --deep --sign "$SIGN_ID" "$APP" >/dev/null 2>&1 || codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
else
  codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
fi
echo "Built $(pwd)/$APP"
