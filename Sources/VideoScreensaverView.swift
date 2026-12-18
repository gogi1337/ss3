import AppKit
import AVFoundation
import ScreenSaver
import os

/// The screensaver's principal class (`NSPrincipalClass` in Info.plist).
///
/// The `@objc` name gives the class a stable, module-independent Objective-C
/// name for the screensaver engine to look up.
@objc(VideoScreensaverView)
final class VideoScreensaverView: ScreenSaverView, PlaybackClient {

    /// Posted by the screensaver engine (macOS 10.x – 27) when the screensaver is
    /// about to be dismissed. Since macOS 14 the legacyScreenSaver host often never
    /// calls `stopAnimation()` on full-screen instances, so this notification is
    /// the dependable way to learn that the screensaver ended.
    static let willStopNotification = Notification.Name("com.apple.screensaver.willstop")

    private let playerView = PlayerLayerView()
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let log = Logger(subsystem: SettingsStore.moduleName, category: "View")

    /// Between `startAnimation()` and `stopAnimation()`.
    private var animationRequested = false
    /// Set when the engine announced the end of the screensaver.
    private var stoppedByEngine = false
    private var isAttached = false
    private lazy var configureSheetController = ConfigureSheetController()

    var playerLayer: AVPlayerLayer { playerView.playerLayer }

    /// `isPreview` is unreliable on modern macOS: legacyScreenSaver passed `true`
    /// for full-screen instances on macOS 10.15–15 (FB7486243), and on macOS 26
    /// it creates extra zero-sized instances. The view's size is the dependable
    /// signal: the System Settings thumbnail is a few hundred points wide, while
    /// every real display is far larger.
    var isPreviewClient: Bool { Self.isPreviewSized(bounds.size) }

    static func isPreviewSized(_ size: NSSize) -> Bool {
        size.width < 640 || size.height < 400
    }

    // MARK: - Initialization

    override init?(frame: NSRect, isPreview: Bool) {
        super.init(frame: frame, isPreview: isPreview)
        commonInit()
        log.info("init frame=\(NSStringFromRect(frame), privacy: .public) isPreview=\(isPreview)")
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        // The video layer renders itself; the engine's timer only drives a cheap
        // once-per-second health check, so keep it slow.
        animationTimeInterval = 1.0
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        playerView.frame = bounds
        playerView.autoresizingMask = [.width, .height]
        addSubview(playerView)

        messageLabel.alignment = .center
        messageLabel.textColor = NSColor(white: 1, alpha: 0.75)
        messageLabel.isSelectable = false
        messageLabel.isHidden = true
        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(messageLabel)
        NSLayoutConstraint.activate([
            messageLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            messageLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            messageLabel.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.8),
        ])

        DistributedNotificationCenter.default().addObserver(self, selector: #selector(screensaverWillStop(_:)),
                                                            name: Self.willStopNotification, object: nil)
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
        // A view that is released without being stopped must not keep the shared
        // player alive: let the controller drop dead clients.
        Task { @MainActor in PlaybackController.shared.performHousekeeping() }
    }

    // MARK: - ScreenSaverView lifecycle

    override func startAnimation() {
        super.startAnimation()
        log.info("startAnimation")
        animationRequested = true
        stoppedByEngine = false
        updatePlaybackParticipation()
    }

    override func stopAnimation() {
        super.stopAnimation()
        log.info("stopAnimation")
        animationRequested = false
        updatePlaybackParticipation()
    }

    override func animateOneFrame() {
        // Rendering is done by AVPlayerLayer on its own; nothing to draw here.
        // Use the (slow) engine tick to recover from stalls and release the
        // player if views disappeared without being stopped.
        if isAttached {
            PlaybackController.shared.performHousekeeping()
        }
    }

    override func draw(_ rect: NSRect) {
        NSColor.black.setFill()
        rect.fill()
    }

    override var isOpaque: Bool { true }

    override var hasConfigureSheet: Bool {
        log.info("hasConfigureSheet queried")
        return true
    }

    override var configureSheet: NSWindow? {
        log.info("configureSheet requested")
        configureSheetController.prepareForPresentation()
        return configureSheetController.window
    }

    // MARK: - View hierarchy

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updatePlaybackParticipation()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updatePlaybackParticipation()
        updateMessageFont()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        playerLayer.contentsScale = scale
    }

    // MARK: - Playback

    /// Attaches to the shared player exactly while this view is animating, on
    /// screen and of non-zero size, and detaches otherwise.
    private func updatePlaybackParticipation() {
        let shouldParticipate = animationRequested && !stoppedByEngine && window != nil
            && bounds.width >= 1 && bounds.height >= 1
        guard shouldParticipate != isAttached else { return }
        isAttached = shouldParticipate
        if shouldParticipate {
            PlaybackController.shared.attach(self)
        } else {
            PlaybackController.shared.detach(self)
            messageLabel.isHidden = true
        }
    }

    func playbackDidChange(state: PlaybackController.State, settings: SaverSettings) {
        playerLayer.videoGravity = settings.scaling.videoGravity
        let message: String?
        switch state {
        case .noVideoSelected:
            message = "No video selected.\nOpen System Settings › Screen Saver › Options… to choose an MP4 file."
        case .failed(let text):
            message = text
        case .idle, .loading, .playing, .finished, .suspended:
            message = nil
        }
        messageLabel.stringValue = message ?? ""
        messageLabel.isHidden = message == nil
        playerView.isHidden = message != nil
        updateMessageFont()
    }

    private func updateMessageFont() {
        let size = max(10, min(28, min(bounds.width, bounds.height) * 0.028))
        if messageLabel.font?.pointSize != size {
            messageLabel.font = .systemFont(ofSize: size, weight: .medium)
        }
    }

    // MARK: - Engine notifications

    @objc func screensaverWillStop(_ note: Notification) {
        // Thumbnails in System Settings keep running while the full-screen saver
        // ends, so only full-screen instances react.
        guard !isPreviewClient else { return }
        log.info("Received com.apple.screensaver.willstop")
        stoppedByEngine = true
        updatePlaybackParticipation()
        scheduleHostExitIfNeeded()
    }

    /// Since macOS 14 the legacyScreenSaver process that hosts third-party savers
    /// stays alive after the screensaver is dismissed and keeps spinning its run
    /// loop and leaked views. When enabled, quit it shortly after the engine
    /// announces the stop; macOS launches a fresh one next time.
    private func scheduleHostExitIfNeeded() {
        guard #available(macOS 14.0, *), !Self.exitScheduled,
              PlaybackController.shared.settings.quitHostWhenStopped,
              Self.isRunningInsideScreenSaverHost else { return }
        Self.exitScheduled = true
        log.info("Quitting the screensaver host in 2 s (macOS 14+ lingering-process workaround)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            // System Settings may host its live thumbnail in this same process;
            // never pull the rug out from under it.
            let ignoreSettingsApp = ProcessInfo.processInfo
                .environment["VIDEOSCREENSAVER_TEST_IGNORE_SYSTEM_SETTINGS"] == "1"  // test harness only
            guard ignoreSettingsApp || !VideoScreensaverView.isSystemSettingsRunning else {
                VideoScreensaverView.exitScheduled = false
                return
            }
            exit(0)
        }
    }

    /// One pending exit per process, however many displays received willstop.
    private static var exitScheduled = false

    static var isRunningInsideScreenSaverHost: Bool {
        let name = ProcessInfo.processInfo.processName
        return name.hasPrefix("legacyScreenSaver") || name == "ScreenSaverEngine"
    }

    static var isSystemSettingsRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").isEmpty
    }

    // MARK: - Diagnostics

    /// A JSON description of this view and the shared player, for the test
    /// harness and troubleshooting (`defaults`-free, read via KVC).
    @objc var diagnosticsJSON: String {
        var info = PlaybackController.shared.diagnostics
        info["attached"] = isAttached
        info["animationRequested"] = animationRequested
        info["stoppedByEngine"] = stoppedByEngine
        info["isPreviewClient"] = isPreviewClient
        info["gravity"] = playerLayer.videoGravity.rawValue
        info["readyForDisplay"] = playerLayer.isReadyForDisplay
        info["layerHasPlayer"] = playerLayer.player != nil
        info["messageVisible"] = !messageLabel.isHidden
        info["message"] = messageLabel.stringValue
        let rect = playerLayer.videoRect
        info["videoRect"] = [rect.origin.x, rect.origin.y, rect.width, rect.height]
        info["bounds"] = [bounds.width, bounds.height]
        guard let data = try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// A view whose backing layer is an `AVPlayerLayer`, so AppKit keeps it sized
/// and ordered correctly with the other subviews.
final class PlayerLayerView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }

    override func makeBackingLayer() -> CALayer {
        let layer = AVPlayerLayer()
        layer.backgroundColor = NSColor.black.cgColor
        layer.videoGravity = .resizeAspect
        return layer
    }

    override var wantsUpdateLayer: Bool { true }

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
