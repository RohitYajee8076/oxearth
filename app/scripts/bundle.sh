#!/bin/sh
# Build, icon-pack, sign, and verify OxEarth.app into app/build/OxEarth.app
# using Apple Command Line Tools (no Xcode required).
#
# The bundle is assembled and signed inside build/OxEarth.app.staging and swapped into place only after
# `codesign --verify --strict` and `plutil -lint` both pass, so a failed build never leaves a broken app behind.
set -eu
cd "$(dirname "$0")/.."

CONFIG="${OXEARTH_CONFIG:-release}"
VERSION="0.3.0"
BUILD_NUMBER="3"
OUT="build"
APP="$OUT/OxEarth.app"
STAGE_DIR="$OUT/OxEarth.app.staging"
STAGE="$STAGE_DIR/OxEarth.app"
ICONSET="$OUT/AppIcon.iconset"
IDENTITY_LOG="$OUT/local-identity.log"
LOCAL_KC="$HOME/Library/Application Support/OxEarth/oxearth-local-dev.keychain-db"

OLD_KCS=""
KC_LIST_CHANGED=0
CLEANED_UP=0

list_user_keychains() {
  security list-keychains -d user | sed -e 's/^[[:space:]]*"//' -e 's/"[[:space:]]*$//'
}
# Reads one keychain path per line from stdin. An empty input sets an empty search list, which is the correct
# restore when the user's list was empty to begin with.
apply_user_keychains() {
  set --
  while IFS= read -r kc; do
    if [ -n "$kc" ]; then
      set -- "$@" "$kc"
    fi
  done
  security list-keychains -d user -s "$@"
}
restore_keychains() {
  if [ "$KC_LIST_CHANGED" -eq 1 ]; then
    KC_LIST_CHANGED=0
    if ! printf '%s\n' "$OLD_KCS" | apply_user_keychains >/dev/null 2>&1; then
      echo "warning: could not restore your keychain search list; check 'security list-keychains -d user'" >&2
    fi
  fi
  if [ -f "$LOCAL_KC" ]; then
    security lock-keychain "$LOCAL_KC" >/dev/null 2>&1 || true
  fi
}
cleanup() {
  [ "$CLEANED_UP" -eq 1 ] && return 0
  CLEANED_UP=1
  restore_keychains
  rm -rf "$STAGE_DIR" "$ICONSET" "$IDENTITY_LOG"
}
trap 'cleanup' EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

mkdir -p "$OUT"

echo "==> Building OxEarthApp (swift build -c $CONFIG)"
swift build -c "$CONFIG" --product OxEarthApp
BIN="$(swift build -c "$CONFIG" --show-bin-path)"

rm -rf "$STAGE_DIR" "$ICONSET"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"
cp "$BIN/OxEarthApp" "$STAGE/Contents/MacOS/OxEarthApp"
cp "Resources/Info.plist" "$STAGE/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$STAGE/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$STAGE/Contents/Info.plist"
REPO_ROOT="$(cd .. && pwd)"
/usr/libexec/PlistBuddy -c "Delete :OxEarthRepoRoot" "$STAGE/Contents/Info.plist" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :OxEarthRepoRoot string $REPO_ROOT" "$STAGE/Contents/Info.plist"
printf 'APPL????' > "$STAGE/Contents/PkgInfo"

echo "==> Generating Meridian Orb AppIcon.icns"
swift "scripts/gen-icon.swift" "$ICONSET"
iconutil -c icns "$ICONSET" -o "$STAGE/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"

sign_adhoc() {
  codesign --force --options runtime --entitlements "Resources/OxEarth.entitlements" --sign - "$STAGE"
}

if [ "${OXEARTH_LOCAL_SIGN:-1}" != "0" ]; then
  if FOUND_ID="$(sh scripts/local-identity.sh 2>"$IDENTITY_LOG")" && [ -n "$FOUND_ID" ] && [ -f "$LOCAL_KC" ]; then
    if [ -s "$IDENTITY_LOG" ]; then cat "$IDENTITY_LOG" >&2; fi
    OLD_KCS="$(list_user_keychains)"
    KC_LIST_CHANGED=1
    printf '%s\n%s\n' "$OLD_KCS" "$LOCAL_KC" | apply_user_keychains
    echo "==> Signing with persistent local identity ($FOUND_ID)"
    codesign --force --options runtime --timestamp=none \
      --entitlements "Resources/OxEarth.entitlements" \
      --keychain "$LOCAL_KC" --sign "$FOUND_ID" "$STAGE"
    restore_keychains
  else
    echo "==> Local signing identity unavailable. Output from scripts/local-identity.sh:" >&2
    if [ -s "$IDENTITY_LOG" ]; then
      sed 's/^/    /' "$IDENTITY_LOG" >&2
    else
      echo "    (no diagnostics were printed)" >&2
    fi
    echo "==> Falling back to ad-hoc signature (macOS permission grants will not persist across rebuilds)"
    sign_adhoc
  fi
else
  echo "==> OXEARTH_LOCAL_SIGN=0; signing ad-hoc (-)"
  sign_adhoc
fi

codesign --verify --strict "$STAGE"
plutil -lint "$STAGE/Contents/Info.plist" >/dev/null

rm -rf "$APP"
mv "$STAGE" "$APP"
rmdir "$STAGE_DIR"

codesign --verify --strict "$APP"
echo "==> Signature: $(codesign -dv "$APP" 2>&1 | grep -E '^(Identifier|Authority|Signature)' | tr '\n' ' ')"
echo "==> Built and verified: app/$APP (v$VERSION, build $BUILD_NUMBER)"
