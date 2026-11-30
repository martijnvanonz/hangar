#!/bin/bash
# Builds dist/Hangar.app and dist/Hangar.zip (Apple Silicon).
# Set HANGAR_SIGN_IDENTITY to a "Developer ID Application" identity to sign for other Macs without a Gatekeeper prompt.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release --arch arm64

if [ ! -f Resources/AppIcon.icns ]; then
  rm -rf .build/AppIcon.iconset && mkdir -p .build/AppIcon.iconset
  swift scripts/icon.swift .build/icon-1024.png
  for s in 16 32 128 256 512; do
    sips -z $s $s .build/icon-1024.png --out .build/AppIcon.iconset/icon_${s}x${s}.png >/dev/null
    d=$((s * 2))
    sips -z $d $d .build/icon-1024.png --out .build/AppIcon.iconset/icon_${s}x${s}@2x.png >/dev/null
  done
  iconutil -c icns .build/AppIcon.iconset -o Resources/AppIcon.icns
fi

APP=dist/Hangar.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build -c release --arch arm64 --show-bin-path)/Hangar" "$APP/Contents/MacOS/Hangar"
cp Resources/Info.plist "$APP/Contents/Info.plist"
if [ -n "${HANGAR_VERSION:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $HANGAR_VERSION" "$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${HANGAR_BUILD:-1}" "$APP/Contents/Info.plist"
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

IDENTITY="${HANGAR_SIGN_IDENTITY:--}"
codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"

rm -f dist/Hangar.zip
ditto -c -k --keepParent "$APP" dist/Hangar.zip
echo "Built $APP ($(du -sh "$APP" | cut -f1)) and dist/Hangar.zip"
