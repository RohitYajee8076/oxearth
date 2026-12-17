#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

[[ $(uname -s) == Darwin ]] || { echo "DMG packaging requires macOS." >&2; exit 2; }
version=0.3.0
name="OxEarth-$version-arm64.dmg"
mkdir -p build dist
umask 077
work="build/dmg-build-$$"
mkdir "$work"
trap 'rm -rf "$work"' EXIT

swift build --package-path app -c release --product OxEarthApp
bin=$(swift build --package-path app -c release --show-bin-path)
mkdir -m 755 "$work/volume"
app="$work/volume/OxEarth.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
chmod 755 "$app" "$app/Contents" "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin/OxEarthApp" "$app/Contents/MacOS/OxEarthApp"
lipo -verify_arch arm64 "$app/Contents/MacOS/OxEarthApp"
plist="$app/Contents/Info.plist"
install -m 644 app/Resources/Info.plist "$plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleVersion 3' "$plist"
plutil -lint "$plist" >/dev/null
printf 'APPL????' > "$app/Contents/PkgInfo"
swift app/scripts/gen-icon.swift "$work/AppIcon.iconset"
iconutil -c icns "$work/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
chmod 644 "$app/Contents/PkgInfo" "$app/Contents/Resources/AppIcon.icns"
codesign --force --options runtime --timestamp=none --entitlements app/Resources/OxEarth.entitlements \
    --sign "${OXEARTH_DMG_SIGN_IDENTITY:--}" "$app"
codesign --verify --deep --strict "$app"
ln -s /Applications "$work/volume/Applications"

# LZFSE is supported on all target macOS versions; the current hdiutil can emit corrupt UDZO images.
hdiutil create -srcfolder "$work/volume" -volname "OxEarth $version" -fs HFS+ -format ULFO "$work/$name"
scripts/check_dmg.sh "$work/$name"
mv -f "$work/$name" "dist/$name"
echo "PASS build_dmg: dist/$name"
