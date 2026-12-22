#!/bin/bash
# Builds "Eject Helper.app" from Sources/EjectHelper.swift — no Xcode project involved.
set -euo pipefail

cd "$(dirname "$0")"

# Use the stable Xcode, not the beta.
if [ -d /Applications/Xcode.app ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

APP="build/Eject Helper.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>              <string>Eject Helper</string>
  <key>CFBundleDisplayName</key>       <string>Eject Helper</string>
  <key>CFBundleExecutable</key>        <string>EjectHelper</string>
  <key>CFBundleIconFile</key>          <string>AppIcon</string>
  <key>CFBundleIdentifier</key>        <string>app.local.ejecthelper</string>
  <key>CFBundlePackageType</key>       <string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key>           <string>1</string>
  <key>LSMinimumSystemVersion</key>    <string>14.0</string>
  <key>NSHighResolutionCapable</key>   <true/>
  <key>NSRemovableVolumesUsageDescription</key>
  <string>Eject Helper inspects which programs are using your external drives so it can eject them.</string>
  <key>NSDesktopFolderUsageDescription</key>
  <string>Eject Helper lists open files on the selected volume.</string>
  <key>NSDocumentsFolderUsageDescription</key>
  <string>Eject Helper lists open files on the selected volume.</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>Eject Helper uses an administrator prompt to inspect or quit system processes when you ask it to.</string>
</dict>
</plist>
PLIST

# Build both slices so the app runs on Intel Macs too, then merge into one universal binary.
compile() {  # $1 = arch
  xcrun swiftc \
    -O \
    -parse-as-library \
    -target "$1-apple-macos14.0" \
    -framework SwiftUI -framework AppKit -framework ApplicationServices \
    -o "build/EjectHelper-$1" \
    Sources/EjectHelper.swift
}

if [ -f Resources/AppIcon.icns ]; then
  cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
else
  echo "WARNING: Resources/AppIcon.icns missing - run Tools/build-icon.sh"
fi

echo "Compiling arm64…";  compile arm64
echo "Compiling x86_64…"; compile x86_64
lipo -create -output "$APP/Contents/MacOS/EjectHelper" build/EjectHelper-arm64 build/EjectHelper-x86_64
rm -f build/EjectHelper-arm64 build/EjectHelper-x86_64

# A Developer ID certificate is what lets other people open the app without a Gatekeeper
# warning. Use it when it exists; fall back to an ad-hoc signature for local use.
# `|| true` matters: with `set -e -o pipefail`, a grep that matches nothing aborts the script.
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
           | grep "Developer ID Application" | head -1 \
           | sed -E 's/.*"(.*)"/\1/' || true)

if [ -n "$IDENTITY" ]; then
  echo "Signing with: $IDENTITY"
  codesign --force --deep --options runtime --timestamp --sign "$IDENTITY" "$APP"
  echo "Signed. Still needs notarizing before sharing — see README."
else
  echo "Signing (ad-hoc — fine locally, Gatekeeper will block it on other Macs)…"
  codesign --force --deep --sign - "$APP"
fi

echo "Built: $(pwd)/$APP  [$(lipo -archs "$APP/Contents/MacOS/EjectHelper")]"
