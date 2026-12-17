import AppKit
import AVFoundation
import AVKit
import UniformTypeIdentifiers

/// The "Options…" sheet shown by System Settings › Screen Saver.
///
/// Built in code (no nib) so the bundle can be compiled with `swiftc` alone.
/// Edits are kept in `pending` and only written to `ScreenSaverDefaults` when
/// the user clicks Save.
@MainActor
final class ConfigureSheetController: NSObject, NSWindowDelegate {
    let window: NSWindow

    private let store = SettingsStore()
    private var pending = SaverSettings()

    // Preview playback (independent of the screensaver's shared player).
    private var previewPlayer: AVQueuePlayer?
    private var previewLooper: AVPlayerLooper?
    private var previewScopedURL: URL?
    private var inspectTask: Task<Void, Never>?
    private var generation = 0

    // Controls.
    private let playerView = AVPlayerView()
    private let placeholderLabel = NSTextField(labelWithString: "No video selected")
    private let infoLabel = NSTextField(labelWithString: "")
    private let pathField = NSTextField(labelWithString: "")
    private let chooseButton = NSButton(title: "Choose Video…", target: nil, action: nil)
    private let removeButton = NSButton(title: "Remove", target: nil, action: nil)
    private let scalingPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let loopCheckbox = NSButton(checkboxWithTitle: "Loop video continuously", target: nil, action: nil)
    private let muteCheckbox = NSButton(checkboxWithTitle: "Mute audio", target: nil, action: nil)
    private let quitHostCheckbox = NSButton(checkboxWithTitle: "Quit the screensaver process when the screensaver ends",
                                            target: nil, action: nil)
    private let saveButton = NSButton(title: "Save", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)

    /// File types offered in the open panel: MP4 first, plus the closely related
    /// M4V and QuickTime containers that AVFoundation plays the same way.
    static let allowedContentTypes: [UTType] = {
        var types: [UTType] = [.mpeg4Movie]
        if let m4v = UTType("com.apple.m4v-video") { types.append(m4v) }
        types.append(.quickTimeMovie)
        return types
    }()

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 560),
                          styleMask: [.titled], backing: .buffered, defer: true)
        super.init()
        window.title = "Video Screensaver Options"
        window.isReleasedWhenClosed = false
        window.delegate = self
        buildInterface()
    }

    /// Loads the saved settings into the controls each time the sheet is shown.
    func prepareForPresentation() {
        pending = store.load()
        syncControls()
        showStoredVideo()
    }

    // MARK: - Interface

    private func buildInterface() {
        let title = NSTextField(labelWithString: "Video Screensaver")
        title.font = .systemFont(ofSize: NSFont.systemFontSize + 2, weight: .semibold)

        playerView.controlsStyle = .none
        playerView.showsFullScreenToggleButton = false
        playerView.allowsPictureInPicturePlayback = false
        playerView.wantsLayer = true
        playerView.layer?.backgroundColor = NSColor.black.cgColor
        playerView.layer?.cornerRadius = 6
        playerView.layer?.masksToBounds = true
        playerView.translatesAutoresizingMaskIntoConstraints = false

        placeholderLabel.textColor = .secondaryLabelColor
        placeholderLabel.alignment = .center
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        playerView.addSubview(placeholderLabel)

        infoLabel.textColor = .secondaryLabelColor
        infoLabel.lineBreakMode = .byWordWrapping
        infoLabel.maximumNumberOfLines = 3
        infoLabel.preferredMaxLayoutWidth = 520

        pathField.lineBreakMode = .byTruncatingMiddle
        pathField.textColor = .labelColor
        pathField.toolTip = nil
        pathField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        configure(chooseButton, action: #selector(chooseVideo(_:)), identifier: "choose")
        configure(removeButton, action: #selector(removeVideo(_:)), identifier: "remove")
        configure(loopCheckbox, action: #selector(optionChanged(_:)), identifier: "loop")
        configure(muteCheckbox, action: #selector(optionChanged(_:)), identifier: "mute")
        configure(quitHostCheckbox, action: #selector(optionChanged(_:)), identifier: "quitHost")
        configure(saveButton, action: #selector(save(_:)), identifier: "save")
        configure(cancelButton, action: #selector(cancel(_:)), identifier: "cancel")
        saveButton.keyEquivalent = "\r"
        cancelButton.keyEquivalent = "\u{1b}"

        scalingPopup.removeAllItems()
        for scaling in VideoScaling.allCases {
            scalingPopup.addItem(withTitle: scaling.displayName)
            scalingPopup.lastItem?.representedObject = scaling.rawValue
        }
        scalingPopup.target = self
        scalingPopup.action = #selector(scalingChanged(_:))
        scalingPopup.identifier = NSUserInterfaceItemIdentifier("scaling")

        quitHostCheckbox.toolTip = """
            Since macOS 14 the process that hosts third-party screensavers keeps running \
            after the screensaver ends. This option quits it so it uses no CPU or memory; \
            macOS starts a new one the next time the screensaver runs.
            """
        if #unavailable(macOS 14.0) { quitHostCheckbox.isHidden = true }

        let fileRow = NSStackView(views: [label("Video:"), pathField, chooseButton, removeButton])
        fileRow.orientation = .horizontal
        fileRow.alignment = .firstBaseline
        fileRow.spacing = 8

        let scalingRow = NSStackView(views: [label("Scaling:"), scalingPopup])
        scalingRow.orientation = .horizontal
        scalingRow.alignment = .firstBaseline
        scalingRow.spacing = 8

        let version = Bundle(for: Self.self).infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let versionLabel = NSTextField(labelWithString: "Version \(version)")
        versionLabel.textColor = .tertiaryLabelColor
        versionLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let buttonRow = NSStackView(views: [versionLabel, spacer, cancelButton, saveButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 12

        let stack = NSStackView(views: [title, playerView, infoLabel, fileRow, scalingRow,
                                        loopCheckbox, muteCheckbox, quitHostCheckbox, buttonRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(14, after: infoLabel)
        stack.setCustomSpacing(20, after: quitHostCheckbox)
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(stack)
        window.contentView = content

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 560),

            playerView.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            playerView.heightAnchor.constraint(equalTo: playerView.widthAnchor, multiplier: 9.0 / 16.0),
            placeholderLabel.centerXAnchor.constraint(equalTo: playerView.centerXAnchor),
            placeholderLabel.centerYAnchor.constraint(equalTo: playerView.centerYAnchor),
            fileRow.widthAnchor.constraint(equalTo: playerView.widthAnchor),
            buttonRow.widthAnchor.constraint(equalTo: playerView.widthAnchor),
            saveButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
            cancelButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
        ])
    }

    private func configure(_ button: NSButton, action: Selector, identifier: String) {
        button.target = self
        button.action = action
        button.identifier = NSUserInterfaceItemIdentifier(identifier)
    }

    private func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.alignment = .right
        field.widthAnchor.constraint(equalToConstant: 60).isActive = true
        return field
    }

    private func syncControls() {
        if let url = pending.videoURLForDisplay {
            pathField.stringValue = url.lastPathComponent
            pathField.toolTip = url.path
        } else {
            pathField.stringValue = "None"
            pathField.toolTip = nil
        }
        removeButton.isEnabled = pending.videoPath != nil || pending.videoBookmark != nil
        if let index = VideoScaling.allCases.firstIndex(of: pending.scaling) {
            scalingPopup.selectItem(at: index)
        }
        loopCheckbox.state = pending.loopEnabled ? .on : .off
        muteCheckbox.state = pending.muted ? .on : .off
        quitHostCheckbox.state = pending.quitHostWhenStopped ? .on : .off
        playerView.videoGravity = pending.scaling.videoGravity
    }

    private func showInfo(_ text: String, isError: Bool = false) {
        infoLabel.stringValue = text
        infoLabel.textColor = isError ? .systemRed : .secondaryLabelColor
    }

    // MARK: - Actions

    @objc private func chooseVideo(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.title = "Choose a Video"
        panel.message = "Choose an MP4 video to play as your screensaver."
        panel.prompt = "Choose"
        panel.allowedContentTypes = Self.allowedContentTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.directoryURL = pending.videoURLForDisplay?.deletingLastPathComponent()
            ?? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first

        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.selectVideo(at: url)
        }
        if window.isVisible {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    /// Validates `url` and, if it plays, makes it the pending selection. An
    /// unusable file leaves the previous selection untouched.
    func selectVideo(at url: URL) {
        // The current preview keeps playing until the new file has been accepted.
        inspectTask?.cancel()
        generation += 1
        let currentGeneration = generation
        showInfo("Checking “\(url.lastPathComponent)”…")
        chooseButton.isEnabled = false
        inspectTask = Task { [weak self] in
            let result = await VideoInspector.inspect(url)
            guard let self, self.generation == currentGeneration else { return }
            self.chooseButton.isEnabled = true
            switch result {
            case .success(let info):
                self.stopPreview()
                self.pending.videoPath = url.path
                self.pending.videoBookmark = SettingsStore.makeBookmark(for: url)
                self.syncControls()
                self.startPreview(info)
            case .failure(let error):
                // Keep whatever was selected before; just explain the problem.
                self.showInfo("Can’t use this file. \(error.message)", isError: true)
            }
        }
    }

    /// Test and scripting hook: same as picking `path` in the open panel.
    @objc func selectVideo(atPath path: String) {
        selectVideo(at: URL(fileURLWithPath: path))
    }

    @objc private func removeVideo(_ sender: Any?) {
        _ = beginInspection()
        pending.videoPath = nil
        pending.videoBookmark = nil
        syncControls()
        showInfo("")
    }

    @objc private func scalingChanged(_ sender: Any?) {
        let raw = scalingPopup.selectedItem?.representedObject as? String
        pending.scaling = raw.flatMap(VideoScaling.init(rawValue:)) ?? .fit
        playerView.videoGravity = pending.scaling.videoGravity
    }

    @objc private func optionChanged(_ sender: Any?) {
        pending.loopEnabled = loopCheckbox.state == .on
        pending.muted = muteCheckbox.state == .on
        pending.quitHostWhenStopped = quitHostCheckbox.state == .on
        previewPlayer?.isMuted = pending.muted
    }

    @objc private func save(_ sender: Any?) {
        store.save(pending)
        dismiss()
    }

    @objc private func cancel(_ sender: Any?) {
        dismiss()
    }

    private func dismiss() {
        stopPreview()
        if let parent = window.sheetParent {
            parent.endSheet(window, returnCode: .OK)
        } else {
            window.orderOut(nil)
        }
    }

    func windowWillClose(_ notification: Notification) {
        stopPreview()
    }

    // MARK: - Preview

    private func showStoredVideo() {
        let currentGeneration = beginInspection()
        guard let resolved = SettingsStore.resolveVideo(pending) else {
            showInfo("Choose an MP4 video. It plays full screen whenever the screensaver starts.")
            return
        }
        if resolved.isSecurityScoped, resolved.url.startAccessingSecurityScopedResource() {
            previewScopedURL = resolved.url
        }
        showInfo("Checking “\(resolved.url.lastPathComponent)”…")
        inspectTask = Task { [weak self] in
            let result = await VideoInspector.inspect(resolved.url)
            guard let self, self.generation == currentGeneration else { return }
            switch result {
            case .success(let info): self.startPreview(info)
            case .failure(let error): self.showInfo(error.message, isError: true)
            }
        }
    }

    private func startPreview(_ info: VideoInfo) {
        // The preview always loops so it keeps showing something; the Loop option
        // applies to the screensaver itself.
        let (player, looper) = PlayerFactory.makePlayer(asset: info.asset, loop: true, muted: pending.muted)
        previewPlayer = player
        previewLooper = looper
        playerView.player = player
        playerView.videoGravity = pending.scaling.videoGravity
        placeholderLabel.isHidden = true
        player.play()
        showInfo("\(info.asset.url.lastPathComponent) — \(info.summary)")
    }

    /// Cancels pending validation and releases the preview player, returning a
    /// token that identifies the new inspection.
    private func beginInspection() -> Int {
        stopPreview()
        generation += 1
        chooseButton.isEnabled = true
        return generation
    }

    private func stopPreview() {
        inspectTask?.cancel()
        inspectTask = nil
        previewLooper?.disableLooping()
        previewLooper = nil
        previewPlayer?.pause()
        previewPlayer?.removeAllItems()
        previewPlayer = nil
        playerView.player = nil
        placeholderLabel.isHidden = false
        if let url = previewScopedURL {
            url.stopAccessingSecurityScopedResource()
            previewScopedURL = nil
        }
    }

    // MARK: - Diagnostics

    /// Snapshot of the sheet for the test harness.
    @objc var diagnosticsJSON: String {
        let info: [String: Any] = [
            "pendingPath": pending.videoPath ?? NSNull(),
            "hasBookmark": pending.videoBookmark != nil,
            "loop": pending.loopEnabled,
            "scaling": pending.scaling.rawValue,
            "muted": pending.muted,
            "quitHost": pending.quitHostWhenStopped,
            "info": infoLabel.stringValue,
            "infoIsError": infoLabel.textColor == .systemRed,
            "previewPlaying": (previewPlayer?.rate ?? 0) > 0,
            "previewGravity": playerView.videoGravity.rawValue,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
