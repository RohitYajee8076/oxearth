#!/bin/bash
set -euo pipefail
if [[ $# -gt 1 ]]; then echo "Usage: $0 [image.dmg]" >&2; exit 2; fi
image=${1:-}
if [[ -n "$image" && "$image" != /* ]]; then image="$PWD/$image"; fi
cd "$(dirname "$0")/.."

[[ $(uname -s) == Darwin ]] || { echo "DMG verification requires macOS." >&2; exit 2; }
brain=scripts/bundle_brain.py
expected_version=$(python3 "$brain" version)
image=${image:-dist/OxEarth-$expected_version-arm64.dmg}
[[ -f "$image" ]] || { echo "Disk image not found: $image" >&2; exit 2; }
umask 077
mkdir -p build
mount="$PWD/build/dmg-check-$$"
home="$PWD/build/dmg-check-home-$$"
mkdir "$mount" "$home"
mounted=0
cleanup() {
    rm -rf "$home"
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
lipo "$app/Contents/MacOS/OxEarthApp" -verify_arch arm64
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
[[ "$version" == "$expected_version" ]] || { echo "Unexpected bundle version: $version (pyproject.toml: $expected_version)" >&2; exit 1; }
[[ -L "$mount/Applications" && $(readlink "$mount/Applications") == /Applications ]] \
    || { echo "Missing or incorrect Applications symlink." >&2; exit 1; }

# Prove the engine is standalone: run the bundled Python straight from the read-only image with a clean
# environment and an empty HOME, so nothing from the repo, a .venv, or another Python can be picked up.
brain_dir="$app/Contents/Resources/brain"
python="$brain_dir/python/bin/python3"
lipo "$python" -verify_arch arm64
python3 "$brain" leaks "$app"
engine_version=$(cd "$home" && env -i HOME="$home" PATH=/usr/bin:/bin \
    PYTHONPATH="$brain_dir/site-packages" PYTHONHOME="$brain_dir/python" "$python" -I -m oxearth --version)
[[ "$engine_version" == "oxearth $expected_version" ]] \
    || { echo "Bundled engine reported '$engine_version', expected 'oxearth $expected_version'." >&2; exit 1; }
echo "bundled engine: $engine_version"
python3 "$brain" smoke "$app"
hdiutil detach "$mount" -quiet
mounted=0
echo "PASS check_dmg: signed arm64 OxEarth.app $version with standalone engine (no external Python); Applications → /Applications; detached"
