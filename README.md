# VideoScreensaver

A native macOS screensaver (`.saver` bundle) that plays an MP4 video of your choice.
It is written in Swift and uses only Apple frameworks: ScreenSaver, AVFoundation,
AVKit and AppKit. It has no third-party code and needs no helper app.

- Loops seamlessly with `AVQueuePlayer` and `AVPlayerLooper`, or plays once and stays on the last frame.
- Aspect Fit (letterbox) or Aspect Fill (crop). Both keep the aspect ratio.
- Full screen at any resolution and on any number of displays. All displays share one
  decoder, so a second monitor doesn't decode the video a second time.
- Missing, empty, corrupted, unsupported and audio-only files show a clear message on
  screen instead of a black screen or a crash.
- Low resource use. Video decoding runs on the hardware decoder, and the main CPU sits
  around 1% with a 1080p H.264 video. Playback pauses while the displays sleep, and
  everything is released when the screensaver ends.
- Options sheet with a file picker (`NSOpenPanel`), a live preview, fit/fill, loop and mute.
- Universal binary (Apple silicon and Intel). Runs on macOS 12 Monterey and later;
  tested on macOS 27.

## Requirements

| | |
|---|---|
| To run | macOS 12.0 or later, Apple silicon or Intel |
| To build | Xcode **or** just the Command Line Tools (`xcode-select --install`), Swift 5.9+ |

If you only have the Command Line Tools, accept the SDK license once:
`sudo xcodebuild -license accept`.

## Quick start

```bash
Scripts/build.sh          # → build/VideoScreensaver.saver (universal, ad-hoc signed)
Scripts/test.sh           # optional: automated tests (opens a few small windows briefly)
Scripts/install.sh --open # → ~/Library/Screen Savers/, then opens System Settings
```

Then go to **System Settings › Screen Saver**, select **VideoScreensaver** (under
"Other"), click **Options…**, pick a video and click **Save**.

## Project layout

```
Sources/
  VideoScreensaverView.swift     ScreenSaverView subclass (NSPrincipalClass): lifecycle, overlay, engine notifications
  PlaybackController.swift       Shared AVQueuePlayer/AVPlayerLooper for all displays; error and sleep handling
  ConfigureSheetController.swift Options sheet: NSOpenPanel, AVPlayerView preview, fit/fill, loop, mute
  VideoInspector.swift           Validates files asynchronously; builds players
  Settings.swift                 ScreenSaverDefaults storage, security-scoped bookmarks
Resources/
  Info.plist                     Bundle configuration (BNDL, NSPrincipalClass = VideoScreensaverView)
  thumbnail.png, thumbnail@2x.png  Icon shown in System Settings
VideoScreensaver.xcodeproj       Xcode project (bundle target, wrapper extension "saver")
Scripts/
  build.sh                       Build with swiftc/lipo/codesign
  install.sh / uninstall.sh      Install to / remove from ~/Library/Screen Savers
  set-video.sh                   Choose the video from the command line (macOS 26+ fallback)
  test.sh                        Build the harness and run all tests
Tools/
  SaverHost/                     Test harness: loads the .saver like the system does
  MakeThumbnail.swift            Regenerates the thumbnail images
```

## Building

### With the script (no Xcode needed)

```bash
Scripts/build.sh
```

Options are set through environment variables:

| Variable | Default | Meaning |
|---|---|---|
| `ARCHS` | `arm64 x86_64` | Architectures to build, e.g. `ARCHS=arm64` |
| `DEPLOYMENT_TARGET` | `12.0` | Minimum macOS version |
| `CONFIGURATION` | `release` | `release` or `debug` |
| `SIGN_IDENTITY` | `-` (ad-hoc) | e.g. `"Developer ID Application: Your Name (TEAMID)"` |

The script compiles each architecture with `swiftc -parse-as-library -Xlinker -bundle`
to get a loadable `MH_BUNDLE`, merges them with `lipo`, assembles
`Contents/{MacOS,Resources,Info.plist}`, then signs and checks the bundle with `codesign`.

### With Xcode

Open `VideoScreensaver.xcodeproj` and build the **VideoScreensaver** target
(Product › Build). The product is `VideoScreensaver.saver` in the build products folder
(Product › Show Build Folder in Finder). It is signed ad-hoc ("Sign to Run Locally").
Set your team and a Developer ID identity if you plan to distribute it.

> The Xcode project was written by hand and passes `plutil -lint`. It has not been
> opened in Xcode yet, because only the Command Line Tools were installed when this
> project was made. `Scripts/build.sh` is the build path that was tested.

## Installing

```bash
Scripts/install.sh                # installs build/VideoScreensaver.saver
Scripts/install.sh path/to/VideoScreensaver.saver --open
```

The script copies the bundle to `~/Library/Screen Savers/` and replaces any older copy.
It also restarts the `legacyScreenSaver` host process, so the next run loads the new
version. Manual install works too: double-click `VideoScreensaver.saver` in Finder, or
copy it into `~/Library/Screen Savers/` yourself.

To uninstall, run `Scripts/uninstall.sh`. Add `--purge` to delete the saved settings too.

## Using it

System Settings › Screen Saver › VideoScreensaver › **Options…**

| Option | Effect |
|---|---|
| Choose Video… | Pick an `.mp4` file (`.m4v` and `.mov` also work). The file is checked before it's accepted. A file that can't be played is rejected with a reason, and your previous choice stays. |
| Scaling | **Aspect Fit** shows the whole video, with black bars if the shapes differ. **Aspect Fill** covers the whole screen and crops the edges. |
| Loop video continuously | On: seamless loop. Off: plays once and holds the last frame. |
| Mute audio | On by default. The small preview in System Settings is always silent. |
| Quit the screensaver process when the screensaver ends | Workaround for a macOS 14+ bug (see below). On by default. |

The preview in the sheet always loops and shows the scaling you selected.

### Without the Options… button (macOS 26 and later)

Since macOS 26, screensavers live under System Settings › Wallpaper. System Settings
there doesn't always show, or open, the Options… button of third-party screensavers.
Use the command-line script instead:

```bash
Scripts/set-video.sh ~/Movies/beach.mp4            # choose the video
Scripts/set-video.sh ~/Movies/beach.mp4 --fill     # … and crop it to fill the screen
Scripts/set-video.sh --no-loop --unmute            # change options only
Scripts/set-video.sh --show                        # print the current settings
Scripts/set-video.sh --clear                       # remove the command-line settings
```

The script writes `~/Library/Application Support/VideoScreensaver/Settings.plist`. The
screensaver reads that file every time it starts. If you later click Save in the
Options sheet, whichever was saved most recently wins.

Keep the video in `~/Movies` or another non-protected folder. Here the video is opened
by path, not chosen in an open panel, so macOS privacy protection may block files in
Desktop, Documents, Downloads, iCloud Drive and external drives.

## How it works on modern macOS

Since macOS 10.15, third-party screensavers don't run in System Settings or
ScreenSaverEngine. They run in `legacyScreenSaver.appex`, a **sandboxed** host process.
Since macOS 14 that host has several bugs that this project works around:

| Problem | What this saver does |
|---|---|
| `stopAnimation()` is often **never called** when the screensaver ends (macOS 14+). The view keeps running in the background. | Also listens for the `com.apple.screensaver.willstop` distributed notification and releases the player when it arrives. `stopAnimation()` is handled as well, for hosts that do call it. |
| The host process **never exits** and old views pile up (macOS 14+). | With the "Quit…" option on, the host exits 2 s after `willstop`. macOS starts a fresh one next time. It never does this while System Settings is open, because System Settings may share the process. |
| `isPreview` is wrong: always `true` on macOS 10.15–15 (FB7486243), and macOS 26 adds extra zero-sized "ghost" views. | Preview mode is detected from the view's size. Views with zero size never start playback. |
| Duplicate views for the same screen (macOS 26). | All views share one player, so duplicates don't decode the video again. |
| `animateOneFrame` timing is unreliable. | Nothing depends on it. `AVPlayerLayer` renders by itself, the engine timer is set to 1 s, and each tick only runs a cheap health check (resume after a stall, release the player if views disappeared). |
| The host is sandboxed. | The selected file is stored as a read-only **security-scoped bookmark**, so the host can reopen it, plus its path for display. If the file is moved or renamed, the bookmark is refreshed automatically. |

Settings are stored with `ScreenSaverDefaults` in
`~/Library/Containers/com.apple.ScreenSaver.Engine.legacyScreenSaver/Data/Library/Preferences/ByHost/local.VideoScreensaver.<UUID>.plist`.

## Troubleshooting

**VideoScreensaver doesn't appear in System Settings.**
Check that the bundle is at `~/Library/Screen Savers/VideoScreensaver.saver`, then quit
and reopen System Settings. Run `codesign --verify --strict ~/Library/Screen\ Savers/VideoScreensaver.saver`;
it must print nothing. On Apple silicon, an unsigned binary won't load.

**I installed a new build but still see the old behaviour.**
The host process keeps the old code loaded. Run `killall legacyScreenSaver` (install.sh
does this for you), then quit and reopen System Settings.

**"The screensaver is not allowed to read …" or "could not be found".**
The file was deleted or moved to another volume, or permission was lost. Open
**Options…** and choose the video again. Files in `~/Movies` work best. Files in
Desktop, Documents, Downloads, iCloud Drive and external drives work after you pick them
in the open panel, but stop working if the bookmark becomes invalid, for example if
the file is replaced.

**"… can't be played" or "does not contain a video track".**
The file is not a video, is damaged, or is audio only. Check that it plays in QuickTime
Player. H.264 and HEVC in MP4 work best. If needed, re-encode with QuickTime Player
(File › Export As…).

**Black screen.**
Open Options and check that a video is selected and the preview plays. To see what the
saver is doing, run:

```bash
log stream --level info --predicate 'subsystem == "local.VideoScreensaver"'
```

then start the screensaver (for example with a hot corner).

**Audio keeps playing or the fans spin after the screensaver ends.**
Make sure "Quit the screensaver process when the screensaver ends" is on, or run
`killall legacyScreenSaver`. This is the macOS 14+ host bug described above.

**"VideoScreensaver.saver can't be opened" on another Mac.**
Ad-hoc signed builds work on the Mac that built them. To distribute, sign with a
Developer ID (`SIGN_IDENTITY=… Scripts/build.sh`) and notarize:
`ditto -c -k --keepParent build/VideoScreensaver.saver VS.zip && xcrun notarytool submit VS.zip --wait …`
then `xcrun stapler staple build/VideoScreensaver.saver`.

**Multi-monitor glitches on macOS 26 and later.**
Apple's host sometimes mixes up screens or starts extra instances. This saver keeps one
shared player, so the cost stays low, but the window placement is done by macOS.

## Tests

`Scripts/test.sh` builds `Tools/SaverHost`, a small app that loads
`VideoScreensaver.saver` the same way macOS does (NSBundle → `NSPrincipalClass` →
`init(frame:isPreview:)`). It runs the real views in on-screen windows and checks:

- Fit/fill sizes, measured with `AVPlayerLayer.videoRect`: letterbox, pillarbox and full coverage.
- Looping (`loopCount`), play-once ending on the last frame, video time advancing.
- Multiple displays sharing one player, and releasing it on the last stop.
- `stopAnimation()` and `willstop` both release the player; the thumbnail keeps running;
  the saver restarts after a stop.
- The thumbnail stays muted; zero-sized ghost views stay idle; settings changes apply while running.
- Error handling: missing, empty, random bytes, text file, truncated MP4, audio-only MP4,
  damaged middle section.
- Bookmarks still resolve after the file is renamed.
- Options sheet: choosing a file, preview, rejecting an invalid file, fit/fill, checkboxes,
  Save and Cancel.
- The host-exit workaround: the process exits with status 0 after `willstop`.

It runs the native slice and, on Apple silicon with Rosetta installed, the x86_64 slice.
Tests write their settings to a temporary file, never to your real screensaver
preferences.
