import AVFoundation
import Foundation
import ScreenSaver

/// How the video is fitted into the screen. Both modes preserve the aspect ratio.
enum VideoScaling: String, CaseIterable {
    /// Whole video visible, letterboxed/pillarboxed with black bars if needed.
    case fit
    /// Screen completely covered, edges of the video cropped if needed.
    case fill

    var videoGravity: AVLayerVideoGravity {
        switch self {
        case .fit: return .resizeAspect
        case .fill: return .resizeAspectFill
        }
    }

    var displayName: String {
        switch self {
        case .fit: return "Aspect Fit (show whole video)"
        case .fill: return "Aspect Fill (fill screen, crop edges)"
        }
    }
}

/// Every user-configurable option of the screensaver.
struct SaverSettings: Equatable {
    /// Absolute path of the selected video, kept for display and as a fallback
    /// when the bookmark cannot be resolved.
    var videoPath: String?
    /// Bookmark of the selected video. Security-scoped when the host process is
    /// sandboxed (it is on macOS 10.15+, where savers run inside legacyScreenSaver).
    var videoBookmark: Data?
    var loopEnabled: Bool = true
    var scaling: VideoScaling = .fit
    var muted: Bool = true
    /// Work around the macOS 14+ bug where the screensaver host process never
    /// exits: terminate it shortly after the system announces the saver stopped.
    var quitHostWhenStopped: Bool = true

    var videoURLForDisplay: URL? {
        videoPath.map { URL(fileURLWithPath: $0) }
    }
}

/// A file the saver should play, plus whether security-scoped access must be
/// started and stopped around its use.
struct ResolvedVideo {
    let url: URL
    let isSecurityScoped: Bool
    /// Fresh bookmark data when the stored bookmark was stale and could be renewed.
    let refreshedBookmark: Data?
}

/// Persistent storage for `SaverSettings`.
///
/// Uses `ScreenSaverDefaults`, the framework's per-module, per-host preference
/// domain. Inside the sandboxed legacyScreenSaver host it lives in
/// `~/Library/Containers/com.apple.ScreenSaver.Engine.legacyScreenSaver/Data/Library/Preferences/ByHost/`.
final class SettingsStore {
    /// Posted (on the local notification center, main thread) after settings are saved.
    static let didChangeNotification = Notification.Name("VideoScreensaver.SettingsDidChange")

    /// Environment variable that redirects storage to a plain plist file. Only the
    /// test harness uses it, so automated tests never touch real preferences.
    static let testSettingsFileEnvironmentKey = "VIDEOSCREENSAVER_SETTINGS_FILE"

    static var moduleName: String {
        Bundle(for: SettingsStore.self).bundleIdentifier ?? "local.VideoScreensaver"
    }

    private enum Key {
        static let videoPath = "VideoPath"
        static let videoBookmark = "VideoBookmark"
        static let loopEnabled = "LoopEnabled"
        static let scaling = "Scaling"
        static let muted = "Muted"
        static let quitHostWhenStopped = "QuitHostWhenStopped"
        static let savedAt = "SavedAt"
    }

    /// Overrides the location of the external settings file (test harness only).
    static let externalSettingsFileEnvironmentKey = "VIDEOSCREENSAVER_EXTERNAL_SETTINGS_FILE"

    private let backend: SettingsBackend
    /// `~/Library/Application Support/VideoScreensaver/Settings.plist`, written by
    /// `Scripts/set-video.sh`. It exists because System Settings on macOS 26+ does
    /// not always offer the Options… button for third-party screensavers, and
    /// other processes cannot write into the screensaver host's sandbox container.
    /// The sandboxed host can still read it (its sandbox allows read-only access
    /// to the file system).
    let externalSettingsURL: URL?

    /// Where the most recent `load()` took its values from.
    private(set) var lastSource = "defaults"

    init() {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment[Self.testSettingsFileEnvironmentKey], !path.isEmpty {
            backend = PlistFileBackend(url: URL(fileURLWithPath: path))
        } else if let defaults = ScreenSaverDefaults(forModuleWithName: Self.moduleName) {
            backend = UserDefaultsBackend(defaults: defaults)
        } else {
            backend = UserDefaultsBackend(defaults: .standard)
        }

        if let path = environment[Self.externalSettingsFileEnvironmentKey], !path.isEmpty {
            externalSettingsURL = URL(fileURLWithPath: path)
        } else if environment[Self.testSettingsFileEnvironmentKey] != nil {
            externalSettingsURL = nil  // tests must not pick up the user's real file
        } else {
            externalSettingsURL = Self.realHomeDirectory
                .appendingPathComponent("Library/Application Support/VideoScreensaver/Settings.plist")
        }
    }

    /// The user's real home folder. Inside the sandbox `NSHomeDirectory()` points
    /// into the host's container instead.
    static var realHomeDirectory: URL {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    func load() -> SaverSettings {
        var values = backend.read()
        lastSource = "ScreenSaverDefaults"

        // The external file wins when it was written after the last Save in the
        // Options sheet.
        if let url = externalSettingsURL,
           let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
           let data = try? Data(contentsOf: url),
           let external = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] {
            let savedAt = values[Key.savedAt] as? Date ?? .distantPast
            if modified > savedAt {
                if external[Key.videoPath] != nil {
                    // A bookmark from the sheet would point at the old file.
                    values.removeValue(forKey: Key.videoBookmark)
                }
                values.merge(external) { _, new in new }
                lastSource = url.path
            }
        }

        let defaults = SaverSettings()
        var settings = SaverSettings()
        settings.videoPath = (values[Key.videoPath] as? String).flatMap { $0.isEmpty ? nil : $0 }
        settings.videoBookmark = values[Key.videoBookmark] as? Data
        settings.loopEnabled = values[Key.loopEnabled] as? Bool ?? defaults.loopEnabled
        settings.scaling = (values[Key.scaling] as? String).flatMap(VideoScaling.init(rawValue:)) ?? defaults.scaling
        settings.muted = values[Key.muted] as? Bool ?? defaults.muted
        settings.quitHostWhenStopped = values[Key.quitHostWhenStopped] as? Bool ?? defaults.quitHostWhenStopped
        return settings
    }

    /// Persists `settings` and, unless `notify` is false, tells running saver
    /// views in this process to pick up the change.
    func save(_ settings: SaverSettings, notify: Bool = true) {
        var values: [String: Any] = [
            Key.loopEnabled: settings.loopEnabled,
            Key.scaling: settings.scaling.rawValue,
            Key.muted: settings.muted,
            Key.quitHostWhenStopped: settings.quitHostWhenStopped,
            Key.savedAt: Date(),
        ]
        if let path = settings.videoPath { values[Key.videoPath] = path }
        if let bookmark = settings.videoBookmark { values[Key.videoBookmark] = bookmark }
        backend.write(values, removing: [Key.videoPath, Key.videoBookmark].filter { values[$0] == nil })
        if notify {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }

    // MARK: - Bookmarks

    /// Creates a bookmark for a file the user picked in an open panel. Prefers a
    /// read-only security-scoped bookmark so the sandboxed host can reopen the
    /// file later; falls back to a plain bookmark where scoping is unavailable.
    static func makeBookmark(for url: URL) -> Data? {
        if let data = try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                            includingResourceValuesForKeys: nil, relativeTo: nil) {
            return data
        }
        return try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// Turns the stored bookmark (or, failing that, the stored path) into a URL.
    /// Returns nil when no video has been selected.
    static func resolveVideo(_ settings: SaverSettings) -> ResolvedVideo? {
        if let bookmark = settings.videoBookmark {
            for scoped in [true, false] {
                var stale = false
                let options: URL.BookmarkResolutionOptions = scoped ? [.withSecurityScope, .withoutUI, .withoutMounting]
                                                                    : [.withoutUI, .withoutMounting]
                guard let url = try? URL(resolvingBookmarkData: bookmark, options: options,
                                         relativeTo: nil, bookmarkDataIsStale: &stale) else { continue }
                var refreshed: Data?
                if stale {
                    // The file moved or was replaced; renew the bookmark while we have access.
                    let accessing = scoped && url.startAccessingSecurityScopedResource()
                    refreshed = makeBookmark(for: url)
                    if accessing { url.stopAccessingSecurityScopedResource() }
                }
                return ResolvedVideo(url: url, isSecurityScoped: scoped, refreshedBookmark: refreshed)
            }
        }
        if let path = settings.videoPath {
            return ResolvedVideo(url: URL(fileURLWithPath: path), isSecurityScoped: false, refreshedBookmark: nil)
        }
        return nil
    }
}

// MARK: - Storage backends

private protocol SettingsBackend {
    func read() -> [String: Any]
    func write(_ values: [String: Any], removing keys: [String])
}

private struct UserDefaultsBackend: SettingsBackend {
    let defaults: UserDefaults

    func read() -> [String: Any] {
        // Another process (System Settings' preview host) may have written new
        // values; pull them in before reading.
        defaults.synchronize()
        return defaults.dictionaryRepresentation()
    }

    func write(_ values: [String: Any], removing keys: [String]) {
        for (key, value) in values { defaults.set(value, forKey: key) }
        for key in keys { defaults.removeObject(forKey: key) }
        // ScreenSaverDefaults buffers writes; flush so the full-screen host sees them.
        defaults.synchronize()
    }
}

private struct PlistFileBackend: SettingsBackend {
    let url: URL

    func read() -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return [:] }
        return plist
    }

    func write(_ values: [String: Any], removing keys: [String]) {
        var current = read()
        for (key, value) in values { current[key] = value }
        for key in keys { current.removeValue(forKey: key) }
        if let data = try? PropertyListSerialization.data(fromPropertyList: current, format: .xml, options: 0) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
