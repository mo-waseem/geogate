#!/bin/bash
# Builds build/GeoGate.app (Apple Silicon + Intel) and build/GeoGate.dmg.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/GeoGate.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/dmg

for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -parse-as-library -target "$arch-apple-macos13.0" \
    Sources/GeoGateApp.swift -o "build/GeoGate-$arch"
done
lipo -create build/GeoGate-arm64 build/GeoGate-x86_64 -output "$APP/Contents/MacOS/GeoGate"
rm build/GeoGate-arm64 build/GeoGate-x86_64

cp Info.plist "$APP/Contents/"
cp Resources/geogate.sh Resources/AppIcon.icns "$APP/Contents/Resources/"
# shortcut: ad-hoc signature, so Gatekeeper warns on other Macs; sign + notarize with a Developer ID to remove the warning.
codesign --force --deep --sign - "$APP"

cp -R "$APP" build/dmg/
ln -s /Applications build/dmg/Applications
hdiutil create -volname "GeoGate" -srcfolder build/dmg -ov -format UDZO build/GeoGate.dmg >/dev/null
rm -rf build/dmg
echo "Built: $APP and build/GeoGate.dmg"
