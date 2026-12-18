import AppKit
import AVFoundation
import os

/// A view that shows the shared player's output.
@MainActor
protocol PlaybackClient: AnyObject {
    var playerLayer: AVPlayerLayer { get }
    /// Preview-sized clients (the System Settings thumbnail) are always muted.
    var isPreviewClient: Bool { get }
    func playbackDidChange(state: PlaybackController.State, settings: SaverSettings)
}

/// Owns the single `AVPlayer` of this process and feeds every attached screen.
///
/// The screensaver engine creates one `ScreenSaverView` per display. Instead of
/// decoding the video once per display, all views attach their `AVPlayerLayer`
/// to one shared player, so the file is decoded once no matter how many
/// monitors are connected. The player exists only while at least one view is
/// attached; the last detach releases the player, its items and file access.
@MainActor
final class PlaybackController: NSObject {
    static let shared = PlaybackController()

    enum State: Equatable {
        /// No view attached; nothing allocated.
        case idle
        case noVideoSelected
        case loading
        case playing
        /// Looping is off and the video reached its end (last frame stays visible).
        case finished
        /// Playback paused because the displays are asleep.
        case suspended
        case failed(String)

        var name: String {
            switch self {
            case .idle: return "idle"
            case .noVideoSelected: return "noVideoSelected"
            case .loading: return "loading"
            case .playing: return "playing"
            case .finished: return "finished"
            case .suspended: return "suspended"
            case .failed: return "failed"
            }
        }
    }

    private(set) var state: State = .idle {
        didSet {
            guard state != oldValue else { return }
            log.info("State: \(self.state.name, privacy: .public)")
            notifyClients()
        }
    }
    private(set) var settings: SaverSettings
    private(set) var player: AVQueuePlayer?
    private(set) var videoInfo: VideoInfo?

    private let store = SettingsStore()
    private let log = Logger(subsystem: SettingsStore.moduleName, category: "Playback")
    private var clients: [ObjectIdentifier: WeakClient] = [:]
    private var looper: AVPlayerLooper?
    private var observations: [NSKeyValueObservation] = []
    private var scopedURL: URL?
    private var loadTask: Task<Void, Never>?
    /// Incremented on every (re)start and teardown; stale async work compares against it.
    private var generation = 0
    private var displaysAsleep = false

    private override init() {
        settings = store.load()
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(settingsDidChange(_:)),
                                               name: SettingsStore.didChangeNotification, object: nil)
        // AVFoundation may post item notifications from background threads, so
        // they are delivered on the main queue explicitly.
        NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: nil,
                                               queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.itemFailedToPlayToEnd(note) }
        }
        NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil,
                                               queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.itemDidPlayToEnd(note) }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(displaysDidSleep(_:)),
                              name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(displaysDidSleep(_:)),
                              name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(displaysDidWake(_:)),
                              name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(displaysDidWake(_:)),
                              name: NSWorkspace.didWakeNotification, object: nil)
    }

    var attachedClientCount: Int {
        pruneDeadClients()
        return clients.count
    }

    // MARK: - Clients

    func attach(_ client: PlaybackClient) {
        pruneDeadClients()
        let id = ObjectIdentifier(client)
        guard clients[id] == nil else { return }
        clients[id] = WeakClient(client)
        log.debug("attach: \(self.clients.count) client(s)")

        if clients.count == 1 {
            start()
        } else {
            client.playerLayer.player = player
            updateMuting()
        }
        client.playerLayer.videoGravity = settings.scaling.videoGravity
        client.playbackDidChange(state: state, settings: settings)
    }

    func detach(_ client: PlaybackClient) {
        client.playerLayer.player = nil
        clients.removeValue(forKey: ObjectIdentifier(client))
        pruneDeadClients()
        log.debug("detach: \(self.clients.count) client(s) left")
        if clients.isEmpty {
            teardown()
        } else {
            updateMuting()
        }
    }

    /// Called periodically by the views. Drops clients that were deallocated
    /// without detaching and nudges playback that stalled unexpectedly.
    func performHousekeeping() {
        pruneDeadClients()
        if clients.isEmpty {
            if state != .idle { teardown() }
            return
        }
        if state == .playing, let player, player.timeControlStatus == .paused, !displaysAsleep {
            log.info("Playback stalled; resuming")
            player.play()
        }
    }

    // MARK: - Lifecycle

    private func start() {
        teardownPlayer()
        settings = store.load()
        log.info("Settings loaded from \(self.store.lastSource, privacy: .public)")
        generation += 1
        let currentGeneration = generation

        guard let resolved = SettingsStore.resolveVideo(settings) else {
            state = .noVideoSelected
            return
        }
        if let refreshed = resolved.refreshedBookmark {
            settings.videoBookmark = refreshed
            store.save(settings, notify: false)
        }
        if resolved.isSecurityScoped, resolved.url.startAccessingSecurityScopedResource() {
            scopedURL = resolved.url
        }

        state = .loading
        let url = resolved.url
        log.info("Loading \(url.path, privacy: .public)")
        loadTask = Task { [weak self] in
            let result = await VideoInspector.inspect(url)
            guard let self, self.generation == currentGeneration, !self.clients.isEmpty else { return }
            switch result {
            case .success(let info):
                self.startPlayback(with: info)
            case .failure(let error):
                self.log.error("Cannot play \(url.path, privacy: .public): \(error.message, privacy: .public)")
                self.fail(error.message)
            }
        }
    }

    private func startPlayback(with info: VideoInfo) {
        videoInfo = info
        let (player, looper) = PlayerFactory.makePlayer(asset: info.asset, loop: settings.loopEnabled,
                                                        muted: settings.muted)
        self.player = player
        self.looper = looper

        // KVO can fire on AVFoundation's internal queues: hop to the main actor
        // before looking at any state.
        let checkHealth: () -> Void = { [weak self] in
            Task { @MainActor in self?.checkPlayerHealth() }
        }
        observations.append(player.observe(\.status) { _, _ in checkHealth() })
        observations.append(player.observe(\.currentItem?.status) { _, _ in checkHealth() })
        if let looper {
            observations.append(looper.observe(\.status) { _, _ in checkHealth() })
        }

        for client in liveClients {
            client.playerLayer.player = player
            client.playerLayer.videoGravity = settings.scaling.videoGravity
        }
        updateMuting()
        if displaysAsleep {
            state = .suspended
        } else {
            player.play()
            state = .playing
        }
    }

    private func checkPlayerHealth() {
        guard let player else { return }
        if player.status == .failed {
            fail("Playback failed: \(player.error?.localizedDescription ?? "unknown error")")
        } else if let looper, looper.status == .failed {
            fail("Looping failed: \(looper.error?.localizedDescription ?? "unknown error")")
        } else if let item = player.currentItem, item.status == .failed {
            fail("The video could not be decoded: \(item.error?.localizedDescription ?? "unknown error")")
        }
    }

    private func fail(_ message: String) {
        teardownPlayer()
        state = .failed(message)
    }

    /// Releases everything: player, looper, observers and file access.
    private func teardown() {
        generation += 1
        teardownPlayer()
        state = .idle
    }

    private func teardownPlayer() {
        loadTask?.cancel()
        loadTask = nil
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        looper?.disableLooping()
        looper = nil
        if let player {
            player.pause()
            player.removeAllItems()
        }
        for client in liveClients { client.playerLayer.player = nil }
        player = nil
        videoInfo = nil
        if let scopedURL {
            scopedURL.stopAccessingSecurityScopedResource()
            self.scopedURL = nil
        }
    }

    // MARK: - Notifications

    @objc private func settingsDidChange(_ note: Notification) {
        settings = store.load()
        guard !clients.isEmpty else { return }
        log.info("Settings changed; restarting playback")
        start()
        for client in liveClients { client.playerLayer.videoGravity = settings.scaling.videoGravity }
        notifyClients()
    }

    private func itemFailedToPlayToEnd(_ note: Notification) {
        guard let item = note.object as? AVPlayerItem, let player, player.items().contains(item) else { return }
        let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
        fail("Playback stopped: \(error?.localizedDescription ?? "the video could not be read to the end")")
    }

    private func itemDidPlayToEnd(_ note: Notification) {
        guard looper == nil, let item = note.object as? AVPlayerItem, let player,
              player.items().contains(item) else { return }
        state = .finished
    }

    @objc private func displaysDidSleep(_ note: Notification) {
        displaysAsleep = true
        guard let player, state == .playing else { return }
        player.pause()
        state = .suspended
    }

    @objc private func displaysDidWake(_ note: Notification) {
        displaysAsleep = false
        guard let player, state == .suspended else { return }
        player.play()
        state = .playing
    }

    // MARK: - Helpers

    private var liveClients: [PlaybackClient] {
        clients.values.compactMap { $0.client }
    }

    private func pruneDeadClients() {
        clients = clients.filter { $0.value.client != nil }
    }

    private func updateMuting() {
        let onlyPreviews = liveClients.allSatisfy { $0.isPreviewClient }
        player?.isMuted = settings.muted || onlyPreviews
    }

    private func notifyClients() {
        for client in liveClients { client.playbackDidChange(state: state, settings: settings) }
    }

    /// JSON-friendly snapshot used by the diagnostics property of the view.
    var diagnostics: [String: Any] {
        var info: [String: Any] = [
            "state": state.name,
            "clients": attachedClientCount,
            "hasPlayer": player != nil,
            "looping": looper != nil,
            "loopCount": looper?.loopCount ?? 0,
            "displaysAsleep": displaysAsleep,
        ]
        if case .failed(let message) = state { info["error"] = message }
        if let player {
            info["rate"] = player.rate
            info["muted"] = player.isMuted
            info["currentTime"] = player.currentTime().seconds
            info["timeControlStatus"] = player.timeControlStatus.rawValue
        }
        if let videoInfo {
            info["videoWidth"] = videoInfo.displaySize.width
            info["videoHeight"] = videoInfo.displaySize.height
            info["duration"] = videoInfo.duration
        }
        return info
    }
}

private final class WeakClient {
    weak var client: PlaybackClient?
    init(_ client: PlaybackClient) { self.client = client }
}
