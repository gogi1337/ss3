#!/bin/bash
# Chooses the screensaver's video (and options) from the command line.
#
#   Scripts/set-video.sh ~/Movies/beach.mp4            use this video
#   Scripts/set-video.sh ~/Movies/beach.mp4 --fill     … cropped to fill the screen
#   Scripts/set-video.sh --no-loop --unmute            change options, keep the video
#   Scripts/set-video.sh --show                        print the current settings
#   Scripts/set-video.sh --clear                       forget these settings
#
# Options: --fit | --fill   --loop | --no-loop   --mute | --unmute
#          --quit-host | --keep-host   --no-restart
#
# Use this when System Settings doesn't offer the Options… button: macOS 26+
# hides it for some third-party screensavers. The settings go to
# ~/Library/Application Support/VideoScreensaver/Settings.plist, which the
# screensaver reads on every start. Whatever was saved last (this script or the
# Options… sheet) wins.
set -euo pipefail

SETTINGS_DIR="$HOME/Library/Application Support/VideoScreensaver"
SETTINGS="$SETTINGS_DIR/Settings.plist"
RESTART=1
VIDEO=""
declare -a EDITS=()

usage() { sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; }

show() {
  if [[ -f "$SETTINGS" ]]; then
    echo "Settings in $SETTINGS:"
    plutil -p "$SETTINGS"
  else
    echo "No command-line settings yet ($SETTINGS does not exist)."
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --fit)        EDITS+=("Scaling -string fit") ;;
    --fill)       EDITS+=("Scaling -string fill") ;;
    --loop)       EDITS+=("LoopEnabled -bool true") ;;
    --no-loop)    EDITS+=("LoopEnabled -bool false") ;;
    --mute)       EDITS+=("Muted -bool true") ;;
    --unmute)     EDITS+=("Muted -bool false") ;;
    --quit-host)  EDITS+=("QuitHostWhenStopped -bool true") ;;
    --keep-host)  EDITS+=("QuitHostWhenStopped -bool false") ;;
    --no-restart) RESTART=0 ;;
    --show)       show; exit 0 ;;
    --clear)      rm -f "$SETTINGS"; echo "Removed $SETTINGS"; exit 0 ;;
    -h|--help)    usage; exit 0 ;;
    -*)           echo "Unknown option $1" >&2; usage >&2; exit 2 ;;
    *)            VIDEO="$1" ;;
  esac
  shift
done

if [[ -z "$VIDEO" && ${#EDITS[@]} -eq 0 ]]; then usage; exit 2; fi

mkdir -p "$SETTINGS_DIR"
[[ -f "$SETTINGS" ]] || plutil -create xml1 "$SETTINGS"

if [[ -n "$VIDEO" ]]; then
  if [[ ! -f "$VIDEO" ]]; then echo "No such file: $VIDEO" >&2; exit 1; fi
  ABSOLUTE="$(cd "$(dirname "$VIDEO")" && pwd -P)/$(basename "$VIDEO")"
  case "$ABSOLUTE" in
    "$HOME/Desktop/"*|"$HOME/Documents/"*|"$HOME/Downloads/"*|"$HOME/Library/Mobile Documents/"*|/Volumes/*)
      echo "Warning: macOS privacy protection may stop the screensaver from reading files in this" >&2
      echo "         location. If it reports that it can't read the video, move it to ~/Movies." >&2 ;;
  esac
  plutil -replace VideoPath -string "$ABSOLUTE" "$SETTINGS"
  echo "Video: $ABSOLUTE"
fi
for EDIT in ${EDITS[@]+"${EDITS[@]}"}; do
  # shellcheck disable=SC2086 # EDIT is "<key> -<type> <value>"
  plutil -replace $EDIT "$SETTINGS"
done
# Make sure the file's timestamp is newer than any earlier Save in the sheet.
touch "$SETTINGS"
plutil -lint -s "$SETTINGS"
show

if [[ "$RESTART" == "1" ]]; then
  for PROCESS in legacyScreenSaver legacyScreenSaver-x86_64; do
    pgrep -xq "$PROCESS" && killall "$PROCESS" 2>/dev/null || true
  done
  echo "The screensaver picks this up the next time it starts."
fi
