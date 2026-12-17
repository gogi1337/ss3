#!/bin/bash
# Installs VideoScreensaver.saver for the current user.
#
#   Scripts/install.sh [path/to/VideoScreensaver.saver] [--open]
#
#   --open        open System Settings › Screen Saver afterwards
#   DEST_DIR=…    install somewhere other than ~/Library/Screen Savers
#   RESTART_HOST=0  don't restart the screensaver host process
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE="$ROOT/build/VideoScreensaver.saver"
OPEN_SETTINGS=0
for ARG in "$@"; do
  case "$ARG" in
    --open) OPEN_SETTINGS=1 ;;
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    *) SOURCE="$ARG" ;;
  esac
done
DEST_DIR="${DEST_DIR:-$HOME/Library/Screen Savers}"
DEST="$DEST_DIR/VideoScreensaver.saver"

if [[ ! -d "$SOURCE" ]]; then
  echo "No screensaver at $SOURCE. Run Scripts/build.sh first." >&2
  exit 1
fi
codesign --verify --strict "$SOURCE" || { echo "Signature check failed for $SOURCE" >&2; exit 1; }

mkdir -p "$DEST_DIR"
if [[ -e "$DEST" ]]; then
  echo "--> Replacing existing $DEST"
  rm -rf "$DEST"
fi
ditto "$SOURCE" "$DEST"
# A locally built bundle is not quarantined, but one copied from a download is.
xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true
echo "==> Installed $DEST"

# Running screensaver host processes keep the previously loaded binary cached
# until they exit; macOS relaunches them on demand.
if [[ "${RESTART_HOST:-1}" == "1" && "$DEST_DIR" == "$HOME/Library/Screen Savers" ]]; then
  for PROCESS in legacyScreenSaver legacyScreenSaver-x86_64; do
    if pgrep -xq "$PROCESS"; then
      killall "$PROCESS" 2>/dev/null && echo "--> Restarted $PROCESS so the new version loads" || true
    fi
  done
fi

cat <<EOF

Next steps:
  1. Open System Settings › Screen Saver
     (macOS 12: System Preferences › Desktop & Screen Saver › Screen Saver).
  2. Select "VideoScreensaver" in the "Other" section.
  3. Click "Options…" and choose an MP4 file.
If System Settings was already open, quit and reopen it to see the new version.
EOF

if [[ "$OPEN_SETTINGS" == "1" ]]; then
  open "x-apple.systempreferences:com.apple.ScreenSaver-Settings.extension" 2>/dev/null \
    || open "/System/Library/PreferencePanes/DesktopScreenEffectsPref.prefPane"
fi
