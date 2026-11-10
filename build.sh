#!/bin/bash
# Builds build/Domain Guard.app (Apple Silicon + Intel) and build/DomainGuard.dmg.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Domain Guard.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/dmg

for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -parse-as-library -target "$arch-apple-macos13.0" \
    Sources/DomainGuardApp.swift -o "build/DomainGuard-$arch"
done
lipo -create build/DomainGuard-arm64 build/DomainGuard-x86_64 -output "$APP/Contents/MacOS/DomainGuard"
rm build/DomainGuard-arm64 build/DomainGuard-x86_64

cp Info.plist "$APP/Contents/"
cp Resources/domainguard.sh Resources/AppIcon.icns "$APP/Contents/Resources/"
# shortcut: ad-hoc signature, so Gatekeeper warns on other Macs; sign + notarize with a Developer ID to remove the warning.
codesign --force --deep --sign - "$APP"

cp -R "$APP" build/dmg/
ln -s /Applications build/dmg/Applications
hdiutil create -volname "Domain Guard" -srcfolder build/dmg -ov -format UDZO build/DomainGuard.dmg >/dev/null
rm -rf build/dmg
echo "Built: $APP and build/DomainGuard.dmg"
