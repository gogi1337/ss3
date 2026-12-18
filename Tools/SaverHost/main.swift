// SaverHost: loads a built VideoScreensaver.saver the same way the macOS
// screensaver engine does (NSBundle → NSPrincipalClass → init(frame:isPreview:)),
// puts its views in real windows and drives them through automated tests.
//
// Usage:
//   SaverHost <path/to/VideoScreensaver.saver> test            run the test suite
//   SaverHost <path/to/VideoScreensaver.saver> exit-test       check the host-exit workaround
//   SaverHost <path/to/VideoScreensaver.saver> show <video>    play a video in a window until Ctrl-C
//
// Settings are redirected to a temporary plist through VIDEOSCREENSAVER_SETTINGS_FILE,
// so tests never touch the real screensaver preferences.

import AppKit
import AVFoundation
import ScreenSaver

// MARK: - Setup

let arguments = CommandLine.arguments
guard arguments.count >= 3 else {
    FileHandle.standardError.write("usage: SaverHost <bundle.saver> test|exit-test|show <video>\n".data(using: .utf8)!)
    exit(2)
}
let bundlePath = arguments[1]
let command = arguments[2]

let workDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("VideoScreensaverTests-\(ProcessInfo.processInfo.processIdentifier)")
try? FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
let settingsFile = workDirectory.appendingPathComponent("settings.plist")
setenv("VIDEOSCREENSAVER_SETTINGS_FILE", settingsFile.path, 1)
let externalSettingsFile = workDirectory.appendingPathComponent("external-settings.plist")
setenv("VIDEOSCREENSAVER_EXTERNAL_SETTINGS_FILE", externalSettingsFile.path, 1)

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let bundle: Bundle = {
    guard let bundle = Bundle(path: bundlePath) else { fatalError("no bundle at \(bundlePath)") }
    do { try bundle.loadAndReturnError() } catch { fatalError("cannot load bundle: \(error)") }
    return bundle
}()
let saverClass: ScreenSaverView.Type = {
    guard let saverClass = bundle.principalClass as? ScreenSaverView.Type else {
        fatalError("NSPrincipalClass of \(bundlePath) is not a ScreenSaverView subclass")
    }
    return saverClass
}()

// MARK: - Helpers

func writeSettings(_ values: [String: Any]) {
    let data = try! PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
    try! data.write(to: settingsFile)
}

func readSettings() -> [String: Any] {
    guard let data = try? Data(contentsOf: settingsFile) else { return [:] }
    return (try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]) ?? [:]
}

func notifySettingsChanged() {
    NotificationCenter.default.post(name: Notification.Name("VideoScreensaver.SettingsDidChange"), object: nil)
}

func spin(_ seconds: TimeInterval) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

@discardableResult
func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        spin(0.05)
    }
    return condition()
}

final class SaverWindow {
    let window: NSWindow
    let view: ScreenSaverView

    init(size: NSSize, isPreview: Bool = false, origin: NSPoint = NSPoint(x: 40, y: 40)) {
        window = NSWindow(contentRect: NSRect(origin: origin, size: size), styleMask: [.borderless],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view = saverClass.init(frame: NSRect(origin: .zero, size: size), isPreview: isPreview)!
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        window.orderFrontRegardless()
    }

    func start() { view.startAnimation() }
    func stop() { view.stopAnimation() }
    func close() { stop(); window.orderOut(nil); window.contentView = nil }

    var diagnostics: [String: Any] {
        let json = view.value(forKey: "diagnosticsJSON") as? String ?? "{}"
        return (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]) ?? [:]
    }
    var state: String { diagnostics["state"] as? String ?? "?" }
    var videoRect: CGRect {
        let values = (diagnostics["videoRect"] as? [Double]) ?? [0, 0, 0, 0]
        return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
    }
    func bool(_ key: String) -> Bool { diagnostics[key] as? Bool ?? false }
    func double(_ key: String) -> Double { (diagnostics[key] as? NSNumber)?.doubleValue ?? -1 }

    func simulateEngineWillStop() {
        view.perform(NSSelectorFromString("screensaverWillStop:"),
                     with: Notification(name: Notification.Name("com.apple.screensaver.willstop")))
    }
}

var passed = 0
var failures: [String] = []

func check(_ condition: Bool, _ description: String, _ context: @autoclosure () -> Any = "") {
    if condition {
        passed += 1
        print("  ✓ \(description)")
    } else {
        failures.append(description)
        print("  ✗ \(description)  \(context())")
    }
}

func scenario(_ name: String, _ body: () throws -> Void) {
    print("▸ \(name)")
    do { try body() } catch { check(false, "\(name) threw", error) }
}

func approx(_ a: Double, _ b: Double, tolerance: Double = 1.5) -> Bool { abs(a - b) <= tolerance }

func baseSettings(video: URL?, loop: Bool = true, scaling: String = "fit", muted: Bool = true,
                  quitHost: Bool = false) -> [String: Any] {
    var values: [String: Any] = ["LoopEnabled": loop, "Scaling": scaling, "Muted": muted, "QuitHostWhenStopped": quitHost]
    if let video { values["VideoPath"] = video.path }
    return values
}

// MARK: - Commands

func runShow(video: String) {
    writeSettings(baseSettings(video: URL(fileURLWithPath: video)))
    let saver = SaverWindow(size: NSSize(width: 960, height: 540))
    saver.start()
    print("Playing \(video). Press Ctrl-C to quit.")
    while true {
        spin(2)
        print(saver.view.value(forKey: "diagnosticsJSON") as? String ?? "")
    }
}

func runExitTest() {
    // The workaround only fires inside the real host; the build script copies
    // this harness under a legacyScreenSaver-prefixed name to exercise it.
    let landscape = workDirectory.appendingPathComponent("exit.mp4")
    try! TestMedia.makeVideo(at: landscape, width: 320, height: 180, seconds: 1)
    writeSettings(baseSettings(video: landscape, quitHost: true))
    let saver = SaverWindow(size: NSSize(width: 800, height: 500))
    saver.start()
    waitUntil { saver.state == "playing" }
    print("state before willstop: \(saver.state)")
    saver.simulateEngineWillStop()
    print("willstop delivered; process should exit with status 0 within ~2 s")
    spin(6)
    print("still running after 6 s")
    exit(3)
}

func runTests() {
    let fm = FileManager.default
    let landscape = workDirectory.appendingPathComponent("landscape 640x360.mp4")
    let portrait = workDirectory.appendingPathComponent("portrait.mp4")
    let short = workDirectory.appendingPathComponent("short.mp4")
    let fastStart = workDirectory.appendingPathComponent("faststart.mp4")
    do {
        try TestMedia.makeVideo(at: landscape, width: 640, height: 360, seconds: 3)
        try TestMedia.makeVideo(at: portrait, width: 360, height: 640, seconds: 2)
        try TestMedia.makeVideo(at: short, width: 320, height: 180, seconds: 1)
        try TestMedia.makeVideo(at: fastStart, width: 640, height: 360, seconds: 4, fastStart: true)
    } catch {
        print("could not create test media: \(error)")
        exit(1)
    }
    print("Test media in \(workDirectory.path)\n")

    scenario("Bundle loads like the screensaver engine loads it") {
        check(NSStringFromClass(saverClass) == "VideoScreensaverView", "principal class is VideoScreensaverView",
              NSStringFromClass(saverClass))
        check(bundle.bundleIdentifier == "local.VideoScreensaver", "bundle identifier")
        let view = saverClass.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600), isPreview: false)!
        check(view.hasConfigureSheet, "hasConfigureSheet is true")
        check(view.animationTimeInterval >= 0.5, "slow engine timer (low CPU)", view.animationTimeInterval)
    }

    scenario("No video selected") {
        writeSettings(baseSettings(video: nil))
        let saver = SaverWindow(size: NSSize(width: 1000, height: 600))
        saver.start()
        check(waitUntil { saver.state == "noVideoSelected" }, "state is noVideoSelected", saver.diagnostics)
        check(saver.bool("messageVisible"), "explanatory message is shown")
        check(!saver.bool("hasPlayer"), "no player is allocated")
        saver.close()
        check(waitUntil { saver.state == "idle" }, "back to idle after stop")
    }

    scenario("Aspect fit keeps the aspect ratio (16:9 video on a 4:3 screen)") {
        writeSettings(baseSettings(video: landscape, scaling: "fit"))
        let saver = SaverWindow(size: NSSize(width: 1200, height: 900))
        saver.start()
        check(waitUntil { saver.state == "playing" }, "state becomes playing", saver.diagnostics)
        check(waitUntil { saver.bool("readyForDisplay") }, "player layer is ready for display", saver.diagnostics)
        let rect = saver.videoRect
        check(approx(rect.width, 1200) && approx(rect.height, 675), "letterboxed to 1200×675", rect)
        check(saver.diagnostics["gravity"] as? String == AVLayerVideoGravity.resizeAspect.rawValue, "gravity resizeAspect")
        let t1 = saver.double("currentTime")
        spin(1.0)
        let t2 = saver.double("currentTime")
        check(t2 > t1, "video time advances", "\(t1) → \(t2)")
        check(saver.bool("muted"), "muted by default")
        saver.close()
        check(waitUntil { saver.state == "idle" }, "stopAnimation returns controller to idle")
        check(!saver.bool("hasPlayer") && !saver.bool("layerHasPlayer"), "stopAnimation releases the player",
              saver.diagnostics)
    }

    scenario("Aspect fill covers the screen without distortion") {
        writeSettings(baseSettings(video: landscape, scaling: "fill"))
        let saver = SaverWindow(size: NSSize(width: 1200, height: 900))
        saver.start()
        check(waitUntil { saver.bool("readyForDisplay") }, "ready for display", saver.diagnostics)
        // videoRect is clipped to the layer, so a filled 16:9 video on a 4:3 view
        // reports the full view: no black bars, and the aspect-preserving fill
        // gravity guarantees no stretching.
        let rect = saver.videoRect
        check(approx(rect.width, 1200) && approx(rect.height, 900), "video covers the whole screen (no bars)", rect)
        check(saver.diagnostics["gravity"] as? String == AVLayerVideoGravity.resizeAspectFill.rawValue,
              "gravity resizeAspectFill (aspect preserved, edges cropped)")
        saver.close()
    }

    scenario("Portrait video is pillarboxed on a landscape screen") {
        writeSettings(baseSettings(video: portrait, scaling: "fit"))
        let saver = SaverWindow(size: NSSize(width: 1280, height: 720))
        saver.start()
        check(waitUntil { saver.bool("readyForDisplay") }, "ready for display", saver.diagnostics)
        let rect = saver.videoRect
        check(approx(rect.width, 405) && approx(rect.height, 720), "pillarboxed to 405×720", rect)
        saver.close()
    }

    scenario("Looping repeats the video indefinitely") {
        writeSettings(baseSettings(video: short, loop: true))
        let saver = SaverWindow(size: NSSize(width: 800, height: 500))
        saver.start()
        check(waitUntil { saver.state == "playing" }, "playing", saver.diagnostics)
        check(saver.bool("looping"), "AVPlayerLooper in use")
        check(waitUntil(timeout: 6) { saver.double("loopCount") >= 2 }, "looped at least twice", saver.diagnostics)
        check(saver.state == "playing", "still playing after loops")
        saver.close()
    }

    scenario("With looping disabled, playback stops on the last frame") {
        writeSettings(baseSettings(video: short, loop: false))
        let saver = SaverWindow(size: NSSize(width: 800, height: 500))
        saver.start()
        check(waitUntil { saver.state == "playing" }, "playing", saver.diagnostics)
        check(!saver.bool("looping"), "no looper")
        check(waitUntil(timeout: 5) { saver.state == "finished" }, "state becomes finished", saver.diagnostics)
        check(saver.double("rate") == 0, "player paused at end")
        check(saver.bool("layerHasPlayer") && !saver.bool("messageVisible"), "last frame stays on screen")
        saver.close()
    }

    scenario("Multiple displays share one decoder") {
        writeSettings(baseSettings(video: landscape))
        let main = SaverWindow(size: NSSize(width: 1000, height: 700), origin: NSPoint(x: 20, y: 20))
        let second = SaverWindow(size: NSSize(width: 900, height: 600), origin: NSPoint(x: 120, y: 120))
        main.start(); second.start()
        check(waitUntil { main.state == "playing" }, "playing", main.diagnostics)
        check(main.double("clients") == 2, "both views attached to the shared player", main.diagnostics)
        check(main.bool("layerHasPlayer") && second.bool("layerHasPlayer"), "both layers show the video")
        check(waitUntil { main.bool("readyForDisplay") && second.bool("readyForDisplay") }, "both layers render")
        second.close()
        check(main.double("clients") == 1 && main.state == "playing", "first display keeps playing after the other stops")
        main.close()
        check(waitUntil { main.state == "idle" } && !main.bool("hasPlayer"), "last stop releases the player")
    }

    scenario("macOS 14+ engine: willstop notification stops full-screen views (stopAnimation is never called)") {
        writeSettings(baseSettings(video: landscape))
        let fullScreen = SaverWindow(size: NSSize(width: 1000, height: 700))
        let thumbnail = SaverWindow(size: NSSize(width: 296, height: 184), isPreview: true,
                                    origin: NSPoint(x: 1100, y: 40))
        fullScreen.start(); thumbnail.start()
        check(waitUntil { fullScreen.state == "playing" }, "playing", fullScreen.diagnostics)
        check(thumbnail.bool("isPreviewClient") && !fullScreen.bool("isPreviewClient"), "preview detected by size")
        fullScreen.simulateEngineWillStop()
        check(!fullScreen.bool("attached") && !fullScreen.bool("layerHasPlayer"), "full-screen view detached",
              fullScreen.diagnostics)
        thumbnail.simulateEngineWillStop()
        check(thumbnail.bool("attached") && thumbnail.state == "playing", "System Settings thumbnail keeps playing")
        thumbnail.close()
        check(waitUntil { fullScreen.state == "idle" } && !fullScreen.bool("hasPlayer"), "player released")
        // The engine may restart the same instance later.
        fullScreen.start()
        check(waitUntil { fullScreen.state == "playing" }, "restart after willstop works")
        fullScreen.close()
    }

    scenario("Settings thumbnail is silent; full-screen honours the mute option") {
        writeSettings(baseSettings(video: landscape, muted: false))
        let thumbnail = SaverWindow(size: NSSize(width: 296, height: 184), isPreview: true)
        thumbnail.start()
        check(waitUntil { thumbnail.state == "playing" }, "thumbnail playing")
        check(thumbnail.bool("muted"), "thumbnail alone is muted")
        let fullScreen = SaverWindow(size: NSSize(width: 1000, height: 700), origin: NSPoint(x: 400, y: 40))
        fullScreen.start()
        check(waitUntil { !fullScreen.bool("muted") }, "full-screen view plays audio when unmuted", fullScreen.diagnostics)
        fullScreen.close(); thumbnail.close()
    }

    scenario("Zero-sized ghost instances (macOS 26) never start a player") {
        writeSettings(baseSettings(video: landscape))
        let ghost = saverClass.init(frame: .zero, isPreview: true)!
        ghost.startAnimation()
        spin(0.5)
        let json = ghost.value(forKey: "diagnosticsJSON") as? String ?? ""
        check(json.contains("\"attached\":false") && json.contains("\"hasPlayer\":false"), "ghost stays detached", json)
        ghost.stopAnimation()
    }

    scenario("Settings changes apply to a running screensaver") {
        writeSettings(baseSettings(video: landscape, scaling: "fit"))
        let saver = SaverWindow(size: NSSize(width: 1200, height: 900))
        saver.start()
        check(waitUntil { saver.bool("readyForDisplay") }, "ready")
        writeSettings(baseSettings(video: portrait, scaling: "fill"))
        notifySettingsChanged()
        check(waitUntil { saver.double("videoWidth") == 360 && saver.bool("readyForDisplay") }, "switched to new video",
              saver.diagnostics)
        check(saver.diagnostics["gravity"] as? String == AVLayerVideoGravity.resizeAspectFill.rawValue, "gravity updated")
        saver.close()
    }

    let errorCases: [(String, URL, String, () throws -> Void)] = {
        let missing = workDirectory.appendingPathComponent("does-not-exist.mp4")
        let random = workDirectory.appendingPathComponent("random.mp4")
        let text = workDirectory.appendingPathComponent("notes.mp4")
        let empty = workDirectory.appendingPathComponent("empty.mp4")
        let truncated = workDirectory.appendingPathComponent("truncated.mp4")
        let audioOnly = workDirectory.appendingPathComponent("audio-only.mp4")
        return [
            ("Audio-only MP4", audioOnly, "does not contain a video track", {
                let convert = Process()
                convert.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
                convert.arguments = ["-f", "mp4f", "-d", "aac", "/System/Library/Sounds/Ping.aiff", audioOnly.path]
                try convert.run()
                convert.waitUntilExit()
            }),
            ("Missing file", missing, "could not be found", {}),
            ("Random bytes named .mp4", random, "", { try TestMedia.writeRandomBytes(to: random, count: 200_000) }),
            ("Text file named .mp4", text, "", { try Data("hello, not a video".utf8).write(to: text) }),
            ("Empty file", empty, "empty", { fm.createFile(atPath: empty.path, contents: Data()) }),
            ("Truncated MP4 (index missing)", truncated, "",
             { try TestMedia.writeTruncatedCopy(of: landscape, to: truncated, fraction: 0.5) }),
        ]
    }()

    for (name, url, expected, prepare) in errorCases {
        scenario("Graceful failure: \(name)") {
            try prepare()
            writeSettings(baseSettings(video: url))
            let saver = SaverWindow(size: NSSize(width: 1000, height: 600))
            saver.start()
            check(waitUntil { saver.state == "failed" }, "state is failed", saver.diagnostics)
            let message = saver.diagnostics["message"] as? String ?? ""
            check(saver.bool("messageVisible") && !message.isEmpty, "message shown: \(message)")
            if !expected.isEmpty { check(message.contains(expected), "message mentions “\(expected)”", message) }
            check(!saver.bool("hasPlayer"), "no player kept around")
            saver.close()
        }
    }

    scenario("Damaged data in the middle of a fast-start MP4") {
        let damaged = workDirectory.appendingPathComponent("damaged-middle.mp4")
        var data = try Data(contentsOf: fastStart)
        let start = data.count / 3
        data.replaceSubrange(start..<(start + data.count / 3), with: Data(repeating: 0, count: data.count / 3))
        try data.write(to: damaged)
        writeSettings(baseSettings(video: damaged))
        let saver = SaverWindow(size: NSSize(width: 1000, height: 600))
        saver.start()
        let settled = waitUntil(timeout: 8) { ["failed", "playing"].contains(saver.state) }
        spin(5)
        print("    (state after 5 s: \(saver.state); AVFoundation may conceal damaged frames)")
        check(settled && saver.state != "?", "does not crash or hang", saver.diagnostics)
        saver.close()
    }

    scenario("Command-line settings file (Scripts/set-video.sh) and the most-recent-save rule") {
        var sheetValues = baseSettings(video: landscape, scaling: "fit")
        sheetValues["SavedAt"] = Date().addingTimeInterval(-3600)
        writeSettings(sheetValues)
        let external: [String: Any] = ["VideoPath": portrait.path, "Scaling": "fill"]
        try PropertyListSerialization.data(fromPropertyList: external, format: .xml, options: 0)
            .write(to: externalSettingsFile)
        let saver = SaverWindow(size: NSSize(width: 1200, height: 900))
        saver.start()
        check(waitUntil { saver.double("videoWidth") == 360 }, "newer external file selects its video",
              saver.diagnostics)
        check(saver.diagnostics["gravity"] as? String == AVLayerVideoGravity.resizeAspectFill.rawValue,
              "and its scaling")
        saver.close()

        sheetValues["SavedAt"] = Date().addingTimeInterval(3600)  // a later Save in the sheet
        writeSettings(sheetValues)
        let again = SaverWindow(size: NSSize(width: 1200, height: 900))
        again.start()
        check(waitUntil { again.double("videoWidth") == 640 }, "a later Save in the sheet wins again",
              again.diagnostics)
        again.close()
        try? fm.removeItem(at: externalSettingsFile)
    }

    scenario("Bookmarks follow a renamed video") {
        let original = workDirectory.appendingPathComponent("bookmarked.mp4")
        try? fm.removeItem(at: original)
        try fm.copyItem(at: short, to: original)
        let bookmark = try original.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                 includingResourceValuesForKeys: nil, relativeTo: nil)
        let renamed = workDirectory.appendingPathComponent("bookmarked-renamed.mp4")
        try? fm.removeItem(at: renamed)
        try fm.moveItem(at: original, to: renamed)
        var values = baseSettings(video: original)
        values["VideoBookmark"] = bookmark
        writeSettings(values)
        let saver = SaverWindow(size: NSSize(width: 800, height: 500))
        saver.start()
        check(waitUntil { saver.state == "playing" }, "renamed file still plays", saver.diagnostics)
        saver.close()
    }

    scenario("Configuration sheet") {
        writeSettings(baseSettings(video: nil))
        let host = SaverWindow(size: NSSize(width: 296, height: 184), isPreview: true)
        guard let sheet = host.view.configureSheet else { check(false, "configureSheet returns a window"); return }
        check(true, "configureSheet returns a window")
        let controller = sheet.delegate as! NSObject
        func sheetState() -> [String: Any] {
            let json = controller.value(forKey: "diagnosticsJSON") as? String ?? "{}"
            return (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]) ?? [:]
        }
        func control<T: NSView>(_ identifier: String, as type: T.Type) -> T? {
            func search(_ view: NSView) -> NSView? {
                if view.identifier?.rawValue == identifier { return view }
                for subview in view.subviews { if let hit = search(subview) { return hit } }
                return nil
            }
            return sheet.contentView.flatMap(search) as? T
        }
        sheet.orderFrontRegardless()
        spin(0.3)
        check(sheetState()["pendingPath"] is NSNull, "starts with no video")

        controller.perform(NSSelectorFromString("selectVideoAtPath:"), with: landscape.path)
        check(waitUntil { sheetState()["previewPlaying"] as? Bool == true }, "preview plays the chosen video", sheetState())
        check((sheetState()["info"] as? String ?? "").contains("640×360"), "shows video details", sheetState()["info"] ?? "")
        check(sheetState()["hasBookmark"] as? Bool == true, "bookmark created for the selection")

        let bad = workDirectory.appendingPathComponent("notes.mp4")
        controller.perform(NSSelectorFromString("selectVideoAtPath:"), with: bad.path)
        check(waitUntil { sheetState()["infoIsError"] as? Bool == true }, "invalid file is rejected with an error",
              sheetState())
        check(sheetState()["pendingPath"] as? String == landscape.path, "previous valid selection kept")

        if let popup = control("scaling", as: NSPopUpButton.self) {
            popup.selectItem(at: 1)
            popup.sendAction(popup.action, to: popup.target)
        }
        check(sheetState()["previewGravity"] as? String == AVLayerVideoGravity.resizeAspectFill.rawValue,
              "preview reflects Aspect Fill")
        control("loop", as: NSButton.self)?.performClick(nil)
        control("mute", as: NSButton.self)?.performClick(nil)
        check(sheetState()["loop"] as? Bool == false && sheetState()["muted"] as? Bool == false, "checkboxes update options")

        control("save", as: NSButton.self)?.performClick(nil)
        spin(0.3)
        let saved = readSettings()
        check(saved["VideoPath"] as? String == landscape.path, "video path saved", saved)
        check(saved["VideoBookmark"] is Data, "bookmark saved")
        check(saved["Scaling"] as? String == "fill" && saved["LoopEnabled"] as? Bool == false
              && saved["Muted"] as? Bool == false, "options saved", saved)
        check(!sheet.isVisible && sheetState()["previewPlaying"] as? Bool == false, "sheet closes and preview stops")

        host.start()
        check(waitUntil { host.state == "playing" }, "screensaver plays the saved video", host.diagnostics)
        host.close()

        // Cancel discards edits.
        _ = host.view.configureSheet
        control("remove", as: NSButton.self)?.performClick(nil)
        control("cancel", as: NSButton.self)?.performClick(nil)
        check(readSettings()["VideoPath"] as? String == landscape.path, "Cancel keeps the saved settings")
    }

    print("\n\(passed) passed, \(failures.count) failed")
    if !failures.isEmpty {
        print("Failures:\n" + failures.map { "  - \($0)" }.joined(separator: "\n"))
    }
    try? fm.removeItem(at: workDirectory)
    exit(failures.isEmpty ? 0 : 1)
}

switch command {
case "test": runTests()
case "exit-test": runExitTest()
case "show" where arguments.count >= 4: runShow(video: arguments[3])
default:
    FileHandle.standardError.write("unknown command \(command)\n".data(using: .utf8)!)
    exit(2)
}
