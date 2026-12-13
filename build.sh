#!/bin/bash
# Builds "Agent RTL.app" and dist/AgentRTL.dmg. No Xcode project, no dependencies.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Agent RTL.app"
NAME=AgentRTL

rm -rf build dist
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/fonts"

swiftc -O -whole-module-optimization -swift-version 5 -parse-as-library \
  Sources/*.swift -o "$APP/Contents/MacOS/$NAME" \
  -framework SwiftUI -framework AppKit

strip -x "$APP/Contents/MacOS/$NAME" 2>/dev/null || true

cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Resources/fonts/*.woff2 "$APP/Contents/Resources/fonts/"
cp Resources/fonts/OFL.txt "$APP/Contents/Resources/fonts/"

codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true

mkdir -p dist/dmg
cp -R "$APP" dist/dmg/
ln -sfn /Applications dist/dmg/Applications
hdiutil create -quiet -volname "Agent RTL" -srcfolder dist/dmg -ov -format UDZO \
  "dist/AgentRTL.dmg"
rm -rf dist/dmg

echo "app: $APP"
echo "dmg: dist/AgentRTL.dmg"
