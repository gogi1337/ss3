#!/bin/bash
# Builds the test harness and runs the automated tests against build/VideoScreensaver.saver.
#
# The harness (Tools/SaverHost) loads the .saver exactly like the screensaver
# engine does and drives real views in on-screen windows, so a few small
# windows flash up while the tests run.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PRODUCT="$ROOT/build/VideoScreensaver.saver"
TOOLS_DIR="$ROOT/build/tools"
SDK="$(xcrun --sdk macosx --show-sdk-path)"

[[ -d "$PRODUCT" ]] || "$ROOT/Scripts/build.sh"
mkdir -p "$TOOLS_DIR"

build_host() { # arch output
  xcrun --sdk macosx swiftc -swift-version 5 -O -target "$1-apple-macos12.0" -sdk "$SDK" \
    -o "$2" "$ROOT"/Tools/SaverHost/*.swift
  codesign --force --sign - "$2" >/dev/null
}

NATIVE_ARCH="$(uname -m)"
echo "==> Building test harness ($NATIVE_ARCH)"
build_host "$NATIVE_ARCH" "$TOOLS_DIR/SaverHost"

echo "==> Running tests ($NATIVE_ARCH slice)"
"$TOOLS_DIR/SaverHost" "$PRODUCT" test

echo
echo "==> Host-exit workaround test"
# The workaround only runs inside the screensaver host, which it recognises by
# process name; run the harness under such a name.
cp "$TOOLS_DIR/SaverHost" "$TOOLS_DIR/legacyScreenSaver-TestHost"
set +e
START=$(date +%s)
VIDEOSCREENSAVER_TEST_IGNORE_SYSTEM_SETTINGS=1 "$TOOLS_DIR/legacyScreenSaver-TestHost" "$PRODUCT" exit-test
STATUS=$?
ELAPSED=$(( $(date +%s) - START ))
set -e
# (The override above makes the saver ignore an open System Settings window,
# which would otherwise — correctly — keep the process alive.)
if [[ $STATUS -eq 0 ]]; then
  echo "  ✓ host process exited cleanly after willstop (${ELAPSED}s)"
else
  echo "  ✗ host process did not exit as expected (status $STATUS)"; exit 1
fi

OTHER_ARCH=""
[[ "$NATIVE_ARCH" == "arm64" ]] && OTHER_ARCH="x86_64"
if [[ -n "$OTHER_ARCH" ]] && lipo -archs "$PRODUCT/Contents/MacOS/VideoScreensaver" | grep -q "$OTHER_ARCH"; then
  if arch -x86_64 /usr/bin/true 2>/dev/null; then
    echo
    echo "==> Running tests ($OTHER_ARCH slice under Rosetta)"
    build_host "$OTHER_ARCH" "$TOOLS_DIR/SaverHost-$OTHER_ARCH"
    arch -x86_64 "$TOOLS_DIR/SaverHost-$OTHER_ARCH" "$PRODUCT" test
  else
    echo "(Rosetta not installed: skipping $OTHER_ARCH run; slice was compiled and linked)"
  fi
fi
echo
echo "==> All tests passed"
