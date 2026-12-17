#!/bin/bash
set -euo pipefail
if [[ $# -gt 1 ]]; then echo "Usage: $0 [image.dmg]" >&2; exit 2; fi
image=${1:-}
if [[ -n "$image" && "$image" != /* ]]; then image="$PWD/$image"; fi
cd "$(dirname "$0")/.."

[[ $(uname -s) == Darwin ]] || { echo "DMG verification requires macOS." >&2; exit 2; }
image=${image:-dist/OxEarth-0.3.0-arm64.dmg}
[[ -f "$image" ]] || { echo "Disk image not found: $image" >&2; exit 2; }
umask 077
mkdir -p build
mount="$PWD/build/dmg-check-$$"
mkdir "$mount"
mounted=0
cleanup() {
    if [[ $mounted == 1 ]]; then
        hdiutil detach "$mount" -quiet || hdiutil detach "$mount" -force -quiet || return
    fi
    rmdir "$mount"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

hdiutil attach -readonly -nobrowse -mountpoint "$mount" "$image"
mounted=1
app="$mount/OxEarth.app"
[[ -d "$app" && ! -L "$app" ]] || { echo "OxEarth.app is missing from the mounted image." >&2; exit 1; }
codesign --verify --deep --strict "$app"
lipo -verify_arch arm64 "$app/Contents/MacOS/OxEarthApp"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
[[ "$version" == 0.3.0 ]] || { echo "Unexpected bundle version: $version" >&2; exit 1; }
[[ -L "$mount/Applications" && $(readlink "$mount/Applications") == /Applications ]] \
    || { echo "Missing or incorrect Applications symlink." >&2; exit 1; }
hdiutil detach "$mount" -quiet
mounted=0
echo "PASS check_dmg: signed arm64 OxEarth.app $version; Applications → /Applications; detached"
