#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
python3 scripts/generate-branding.py
mkdir -p mac/build
stage="$(mktemp -d "$root/mac/build/branding.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
icon() { bun mac/node_modules/.bin/tauri icon "$1" --output "$2"; }
icon mac/src-tauri/icons/source.svg mac/src-tauri/icons
icon branding/ios-icon.svg "$stage/ios"
icon branding/mark-square.svg "$stage/mark"
cp "$stage/ios/ios/AppIcon-512@2x.png" ios/App/Assets.xcassets/AppIcon.appiconset/icon.png
cp "$stage/mark/icon.png" ios/App/Assets.xcassets/OperatorMark.imageset/icon.png
cp "$stage/mark/icon.png" ios/Recording/Assets.xcassets/OperatorIcon.imageset/icon.png
cp mac/src-tauri/icons/icon.ico server/web/public/favicon.ico
sips -z 180 180 "$stage/ios/icon.png" --out server/web/public/apple-touch-icon.png >/dev/null
icon mac/src-tauri/icons/tray.svg "$stage/tray"
cp "$stage/tray/64x64.png" mac/src-tauri/icons/tray.png

# Native Apple artwork is owned by DesignKit. Legacy web/Tauri artwork above stays separate.
designkit="${DESIGNKIT_PATH:-$root/../design-kit}"
python3 "$designkit/scripts/sync-app-icons.py" "${DESIGNKIT_BRAND_ASSETS:-$designkit/.build/play/exported-brands}" --operator "$root"

# Keyboard artwork must use the same final native assets as the containing app.
mkdir -p ios/Keyboard/Assets.xcassets
cp -R ios/App/Assets.xcassets/OperatorMark.imageset ios/Keyboard/Assets.xcassets/
cp -R ios/App/Assets.xcassets/AppIcon.appiconset ios/Keyboard/Assets.xcassets/
