#!/bin/sh
# Run OxEarth Swift Testing suites cleanly under Apple Command Line Tools (no Xcode required).
set -eu
cd "$(dirname "$0")/.."

CLT_FW="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
CLT_LIB="/Library/Developer/CommandLineTools/Library/Developer/usr/lib"
CLT_PLUGINS="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"

if [ -d "$CLT_FW/Testing.framework" ] && ! xcrun --show-sdk-platform-path >/dev/null 2>&1; then
  if [ -d "$CLT_PLUGINS" ]; then
    exec swift test \
      -Xswiftc -F -Xswiftc "$CLT_FW" \
      -Xswiftc -plugin-path -Xswiftc "$CLT_PLUGINS" \
      -Xlinker -rpath -Xlinker "$CLT_FW" \
      -Xlinker -rpath -Xlinker "$CLT_LIB" \
      "$@"
  fi
  exec swift test \
    -Xswiftc -F -Xswiftc "$CLT_FW" \
    -Xlinker -rpath -Xlinker "$CLT_FW" \
    -Xlinker -rpath -Xlinker "$CLT_LIB" \
    "$@"
fi

exec swift test "$@"
