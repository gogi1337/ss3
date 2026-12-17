#!/bin/bash
# Removes VideoScreensaver.saver from ~/Library/Screen Savers.
#   Scripts/uninstall.sh [--purge]    --purge also deletes the saved settings
set -euo pipefail

DEST="${DEST_DIR:-$HOME/Library/Screen Savers}/VideoScreensaver.saver"
if [[ -e "$DEST" ]]; then
  rm -rf "$DEST"
  echo "==> Removed $DEST"
else
  echo "Not installed at $DEST"
fi

if [[ "${1:-}" == "--purge" ]]; then
  # Settings live in the sandbox container of the screensaver host (macOS 10.15+),
  # or in ~/Library/Preferences/ByHost when a saver runs unsandboxed.
  for DIR in \
    "$HOME/Library/Containers/com.apple.ScreenSaver.Engine.legacyScreenSaver/Data/Library/Preferences/ByHost" \
    "$HOME/Library/Containers/com.apple.ScreenSaver.Engine.legacyScreenSaver.x86-64/Data/Library/Preferences/ByHost" \
    "$HOME/Library/Preferences/ByHost"; do
    for FILE in "$DIR"/local.VideoScreensaver.*.plist; do
      [[ -e "$FILE" ]] || continue
      rm -f "$FILE"
      echo "==> Removed settings $FILE"
    done
  done
fi

for PROCESS in legacyScreenSaver legacyScreenSaver-x86_64; do
  pgrep -xq "$PROCESS" && killall "$PROCESS" 2>/dev/null || true
done
echo "Quit and reopen System Settings if it is open."
