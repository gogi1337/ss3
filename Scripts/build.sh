#!/bin/bash
# Builds build/VideoScreensaver.saver with Apple's command-line tools only
# (swiftc, lipo, codesign, plutil). Works with either Xcode or just the
# Command Line Tools installed.
#
# Environment overrides:
#   ARCHS="arm64 x86_64"     architectures to build (default: universal)
#   DEPLOYMENT_TARGET=12.0   minimum macOS version
#   CONFIGURATION=release    release (optimized) or debug
#   SIGN_IDENTITY=-          codesign identity; "-" = ad-hoc. Use a
#                            "Developer ID Application: …" identity to distribute.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ARCHS="${ARCHS:-arm64 x86_64}"
DEPLOYMENT_TARGET="${DEPLOYMENT_TARGET:-12.0}"
CONFIGURATION="${CONFIGURATION:-release}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

NAME="VideoScreensaver"
BUILD_DIR="$ROOT/build"
OBJ_DIR="$BUILD_DIR/intermediates"
PRODUCT="$BUILD_DIR/$NAME.saver"
SOURCES=("$ROOT"/Sources/*.swift)

SDK="$(xcrun --sdk macosx --show-sdk-path)"
SWIFTC="$(xcrun --sdk macosx --find swiftc)"

case "$CONFIGURATION" in
  release) OPT_FLAGS=(-O -whole-module-optimization) ;;
  debug)   OPT_FLAGS=(-Onone -g -DDEBUG) ;;
  *) echo "Unknown CONFIGURATION '$CONFIGURATION'" >&2; exit 1 ;;
esac

echo "==> Building $NAME.saver ($CONFIGURATION; $ARCHS; macOS $DEPLOYMENT_TARGET+)"
rm -rf "$PRODUCT" "$OBJ_DIR"
mkdir -p "$OBJ_DIR"

SLICES=()
for ARCH in $ARCHS; do
  echo "--> Compiling $ARCH"
  OUT="$OBJ_DIR/$NAME-$ARCH"
  # -parse-as-library + -Xlinker -bundle: produce a loadable MH_BUNDLE (the
  # Mach-O type NSBundle expects for plug-ins) instead of an executable.
  "$SWIFTC" \
    -module-name "$NAME" \
    -target "$ARCH-apple-macos$DEPLOYMENT_TARGET" \
    -sdk "$SDK" \
    -swift-version 5 \
    "${OPT_FLAGS[@]}" \
    -parse-as-library \
    -emit-executable \
    -Xlinker -bundle \
    -framework ScreenSaver -framework AVFoundation -framework AVKit -framework AppKit \
    -framework CoreMedia -framework UniformTypeIdentifiers \
    -o "$OUT" \
    "${SOURCES[@]}"
  SLICES+=("$OUT")
done

echo "--> Assembling bundle"
mkdir -p "$PRODUCT/Contents/MacOS" "$PRODUCT/Contents/Resources"
lipo -create "${SLICES[@]}" -output "$PRODUCT/Contents/MacOS/$NAME"
cp "$ROOT/Resources/Info.plist" "$PRODUCT/Contents/Info.plist"
plutil -lint -s "$PRODUCT/Contents/Info.plist"
printf 'BNDL????' > "$PRODUCT/Contents/PkgInfo"
for IMAGE in thumbnail.png thumbnail@2x.png; do
  if [[ -f "$ROOT/Resources/$IMAGE" ]]; then cp "$ROOT/Resources/$IMAGE" "$PRODUCT/Contents/Resources/"; fi
done

echo "--> Signing (identity: $SIGN_IDENTITY)"
SIGN_ARGS=(--force --sign "$SIGN_IDENTITY")
if [[ "$SIGN_IDENTITY" != "-" ]]; then SIGN_ARGS+=(--options runtime --timestamp); fi
codesign "${SIGN_ARGS[@]}" "$PRODUCT"
codesign --verify --strict --verbose=1 "$PRODUCT"

echo "==> Built $PRODUCT"
echo "    Architectures: $(lipo -archs "$PRODUCT/Contents/MacOS/$NAME")"
echo "    Mach-O type:   $(file -b "$PRODUCT/Contents/MacOS/$NAME" | head -1)"
