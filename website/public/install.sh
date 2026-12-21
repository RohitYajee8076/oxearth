#!/bin/sh
# OxEarth CLI Installer (v0.3.0) — verifies SHA-256 checksums before installing anything; never escalates privileges.
# This installs the `oxearth` command-line tool. For the Mac app, download the .dmg from https://rohityajee8076.github.io/oxearth/.
# Env overrides for testing/custom installs: OXEARTH_RELEASE_URL, OXEARTH_INSTALL_DIR, OXEARTH_VERSION
set -eu

WORK_DIR=""

cleanup() {
  if [ -n "$WORK_DIR" ]; then
    rm -rf "$WORK_DIR"
  fi
}

die() {
  printf 'OxEarth install error: %s\n' "$1" >&2
  exit 1
}

fetch() {
  if [ "${OXEARTH_ALLOW_FILE_URL:-0}" = "1" ]; then
    curl -fsSL --proto '=https,file' --proto-redir '=https' --tlsv1.2 --retry 2 "$1" -o "$2"
  else
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 2 "$1" -o "$2"
  fi
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print tolower($1)}'
  else
    shasum -a 256 "$1" | awk '{print tolower($1)}'
  fi
}

verify_checksum() {
  sums_file="$1"
  artifact_name="$2"
  artifact_path="$3"

  expected="$(awk -v name="$artifact_name" '
    {
      f = $2
      sub(/^\*/, "", f)
      if (f == name) { print tolower($1); exit }
    }
  ' "$sums_file")"

  [ -n "$expected" ] || die "missing SHA256SUMS entry for $artifact_name"
  case "$expected" in
    *[!0-9a-f]*) die "malformed SHA256SUMS hash for $artifact_name" ;;
  esac
  [ "${#expected}" -eq 64 ] || die "invalid SHA-256 length for $artifact_name"

  actual="$(sha256_of "$artifact_path")"
  [ "$actual" = "$expected" ] || die "SHA-256 mismatch for $artifact_name (expected $expected, got $actual)"
  printf 'Checksum OK (%s)\n' "$artifact_name"
}

main() {
  printf 'OxEarth CLI Installer\n'
  command -v python3 >/dev/null 2>&1 || die "python3 (>=3.9) with venv is required"
  python3 -c 'import sys, venv, ensurepip; sys.exit(0 if sys.version_info >= (3, 9) else 1)' >/dev/null 2>&1 ||
    die "python3 (>=3.9) with venv and ensurepip is required"
  command -v curl >/dev/null 2>&1 || die "curl is required"
  if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
    die "shasum or sha256sum is required"
  fi

  OXEARTH_VERSION="${OXEARTH_VERSION:-0.3.0}"
  release_base="${OXEARTH_RELEASE_URL:-https://github.com/RohitYajee8076/oxearth/releases/download/v${OXEARTH_VERSION}}"
  install_dir="${OXEARTH_INSTALL_DIR:-$HOME/.oxearth}"
  wheel_name="oxearth-${OXEARTH_VERSION}-py3-none-any.whl"
  VENV="$install_dir/.venv"
  umask 077
  if [ "$install_dir" = "$HOME/.oxearth" ]; then
    mkdir -p "$HOME/.oxearth" || die "could not create $HOME/.oxearth"
    chmod 700 "$HOME/.oxearth" || die "could not secure $HOME/.oxearth"
  else
    mkdir -p "$install_dir" || die "could not create $install_dir"
  fi

  stage_dir="$install_dir/.install-$$"
  trap cleanup EXIT
  trap 'exit 1' HUP INT TERM
  mkdir "$stage_dir" || die "could not create private staging directory"
  WORK_DIR="$stage_dir"
  fetch "$release_base/SHA256SUMS" "$WORK_DIR/SHA256SUMS" || die "could not fetch SHA256SUMS"
  fetch "$release_base/$wheel_name" "$WORK_DIR/$wheel_name" || die "could not fetch $wheel_name"
  verify_checksum "$WORK_DIR/SHA256SUMS" "$wheel_name" "$WORK_DIR/$wheel_name"

  python3 -m venv "$VENV" || die "could not create the CLI virtual environment"
  "$VENV/bin/python" -m pip install --quiet --upgrade "$WORK_DIR/$wheel_name" || die "could not install the CLI wheel"

  printf 'Installed the OxEarth CLI at %s/bin/oxearth\n' "$VENV"
  printf 'Run: "%s/bin/oxearth" doctor\n' "$VENV"
  printf 'Looking for the Mac app? Download the .dmg: https://github.com/RohitYajee8076/oxearth/releases/latest/download/OxEarth-0.3.0-arm64.dmg\n'
}

# Truncation guard: a partial download stops before reaching this final line.
main "$@"
