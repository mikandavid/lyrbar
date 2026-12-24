import AppKit

enum PlayerAccountState: Equatable {
    case needsClientID
    case needsLogin
    case needsReauthorization
    case authorizing
    case storageFailure(UserFacingIssue)
    case ready

    var isStorageFailure: Bool {
        if case .storageFailure = self { return true }
        return false
    }
}

/// The player: cover and title on top, lyrics in the middle, controls below.
/// It always has the same size; states replace the lyrics instead of the panel.
@MainActor
final class PlayerViewController: NSViewController {
    enum Sheet { case queue, devices }

    private weak var engine: LyricsEngine?
    var accountState: PlayerAccountState = .needsClientID

    var onSeek: ((Int) -> Void)?
    var onPrevious: (() -> Void)?
    var onPlayPause: (() -> Void)?
    var onNext: (() -> Void)?
    var onShuffle: ((Bool) -> Void)?
    var onRepeat: ((RepeatMode) -> Void)?
    var onVolume: ((Int) -> Void)?
    var onLike: ((Bool) -> Void)?
    var onRequestDevices: (() -> Void)?
    var onSelectDevice: ((String) -> Void)?
    var onNudgeTiming: ((Int) -> Void)?
    var onSelectMatch: ((_ trackID: String, _ fingerprint: String) -> Void)?
    var onTrash: (() -> Bool)?
    var onUndoWrongLyrics: ((String, String) -> Bool)?
    var onReloadLyrics: (() -> Void)?
    var onResume: (() -> Void)?
    var onCopySongLink: (() -> Bool)?
    var onShowSettings: ((PreferencesSection?) -> Void)?
    var onLogin: (() -> Void)?
    var onCancelLogin: (() -> Void)?
    var onConnect: ((String) -> Void)?
    var onOpenSpotify: (() -> Void)?
    var onRetry: (() -> Void)?
    var onQuit: (() -> Void)?

    // Header
    private let background = AmbientBackgroundView()
    private let cover = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "Lyrbar")
    private let artistLabel = NSTextField(labelWithString: "")
    private let likeButton = IconButton(symbol: "heart", label: "Like", pointSize: 14, diameter: 32)
    private let moreButton = IconButton(symbol: "ellipsis", label: "More", pointSize: 14, diameter: 32)

    // Middle
    private let stage = FlippedView()
    private let lyrics = LyricsListView()
    private let timingChip = FlippedView()
    private let timingLabel = NSTextField(labelWithString: "")
    private let laterButton = IconButton(symbol: "minus", label: "Show Lyrics Later", pointSize: 10, diameter: 26)
    private let earlierButton = IconButton(symbol: "plus", label: "Show Lyrics Earlier", pointSize: 10, diameter: 26)
    private let queueSheet = PlayerSheetView(title: "Next Up")
    private let deviceSheet = PlayerSheetView(title: "Play On")
    private let notice = NoticeCard()
    private let stateStack = NSStackView()
    private lazy var setupGuide = SetupGuideView(redirectURI: Settings.shared.redirectURI)
    private let stateIcon = NSImageView()
    private let stateBird = LyrebirdView(frame: NSRect(x: 0, y: 0, width: 130, height: 92))
    private let setupBird = LyrebirdView(frame: NSRect(x: 288, y: 536, width: 84, height: 60))
    private let stateTitle = NSTextField(labelWithString: "")
    private let stateDetail = NSTextField(wrappingLabelWithString: "")
    private let primaryButton = NSButton(title: "", target: nil, action: nil)
    private let secondaryButton = NSButton(title: "", target: nil, action: nil)

    // Controls
    private let controls = FlippedView()
    private let progress = BarSlider()
    private let elapsedLabel = NSTextField(labelWithString: "0:00")
    private let remainingLabel = NSTextField(labelWithString: "0:00")
    private let queueButton = IconButton(symbol: "list.bullet", label: "Queue", pointSize: 13, diameter: 36)
    private let shuffleButton = IconButton(symbol: "shuffle", label: "Shuffle", pointSize: 13, diameter: 36)
    private let previousButton = IconButton(symbol: "backward.fill", label: "Previous Track", pointSize: 16, diameter: 36)
    private let playButton = IconButton(symbol: "play.fill", label: "Play", pointSize: 19, diameter: 46, style: .prominent)
    private let nextButton = IconButton(symbol: "forward.fill", label: "Next Track", pointSize: 16, diameter: 36)
    private let repeatButton = IconButton(symbol: "repeat", label: "Repeat", pointSize: 13, diameter: 36)
    private let deviceButton = IconButton(symbol: "laptopcomputer", label: "Devices and Volume", pointSize: 13, diameter: 36)

    private(set) var openSheet: Sheet?
    private var refreshTimer: Timer?
    private var artworkTask: Task<Void, Never>?
    private var artworkURL: String?
    private var shownTrackID: String?
    private var lyricsKey: String?
    private var skipDirection: CGFloat = 1
    private var lastFill: (index: Int, isPlaying: Bool, position: Int, at: TimeInterval)?
    private var undo: (trackID: String, fingerprint: String)?
    private var matchPopover: NSPopover?
    private var primaryAction: (() -> Void)?
    private var secondaryAction: (() -> Void)?

    private static let placeholder: NSImage = {
        let image = NSImage(size: NSSize(width: 27, height: 19), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            LyrebirdArt.drawGlyph(in: context, size: rect.size, asleep: false)
            return true
        }
        image.isTemplate = true
        return image
    }()

    init(engine: LyricsEngine) {
        self.engine = engine
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        refreshTimer?.invalidate()
        artworkTask?.cancel()
    }

    // MARK: Construction

    override func loadView() {
        let size = PlayerTheme.panelSize
        let root = PlayerRootView(frame: NSRect(origin: .zero, size: size))
        root.onKey = { [weak self] in self?.handleKey($0) ?? false }
        root.onHover = { [weak self] in self?.updateTimingChip(pointer: $0) }
        preferredContentSize = size
        view = root

        background.frame = root.bounds
        root.addSubview(background)
        buildStage(in: root)
        buildHeader(in: root)
        buildControls(in: root)
        updateColors()
    }

    private func buildHeader(in root: NSView) {
        cover.frame = NSRect(x: 18, y: 16, width: 46, height: 46)
        cover.wantsLayer = true
        cover.layer?.cornerRadius = 9
        cover.layer?.masksToBounds = true
        cover.imageScaling = .scaleProportionallyUpOrDown
        cover.contentTintColor = PlayerTheme.secondaryInk
        cover.image = Self.placeholder
        root.addSubview(cover)

        titleLabel.frame = NSRect(x: 76, y: 19, width: 236, height: 20)
        titleLabel.font = PlayerTheme.voiceFont(size: 16)
        titleLabel.textColor = PlayerTheme.ink
        artistLabel.frame = NSRect(x: 76, y: 39, width: 236, height: 18)
        artistLabel.font = .systemFont(ofSize: 13)
        artistLabel.textColor = PlayerTheme.secondaryInk
        for label in [titleLabel, artistLabel] {
            label.lineBreakMode = .byTruncatingTail
            label.wantsLayer = true
            root.addSubview(label)
        }
        place(likeButton, at: NSPoint(x: 322, y: 23), in: root, action: #selector(likeTapped))
        place(moreButton, at: NSPoint(x: 356, y: 23), in: root, action: #selector(moreTapped))
    }

    private func buildStage(in root: NSView) {
        stage.frame = NSRect(x: 0, y: 72, width: 400, height: 446)
        stage.wantsLayer = true
        stage.layer?.masksToBounds = true
        root.addSubview(stage)

        lyrics.frame = stage.bounds
        lyrics.onSeek = { [weak self] time in
            guard let self, let engine = self.engine else { return }
            self.onSeek?(LyricsTiming.playbackPosition(
                forLyricAt: time, effectiveOffsetMs: engine.effectiveOffsetMs,
                durationMs: engine.nowPlaying?.durationMs))
        }
        stage.addSubview(lyrics)

        timingChip.frame = NSRect(x: 400 - 14 - 112, y: 446 - 38, width: 112, height: 30)
        timingChip.wantsLayer = true
        timingChip.layer?.cornerRadius = 15
        timingChip.alphaValue = 0
        timingChip.toolTip = "Lyric timing for this song"
        timingLabel.frame = NSRect(x: 28, y: 7, width: 56, height: 16)
        timingLabel.alignment = .center
        timingLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        timingLabel.textColor = PlayerTheme.ink
        timingChip.addSubview(timingLabel)
        place(laterButton, at: NSPoint(x: 2, y: 2), in: timingChip, action: #selector(laterTapped))
        place(earlierButton, at: NSPoint(x: 84, y: 2), in: timingChip, action: #selector(earlierTapped))
        stage.addSubview(timingChip)

        buildStateView(in: root)

        for sheet in [queueSheet, deviceSheet] {
            sheet.frame = NSRect(x: 8, y: 20, width: 384, height: 426)
            sheet.isHidden = true
            stage.addSubview(sheet)
        }
        deviceSheet.volume.onCommit = { [weak self] in self?.onVolume?(Int(($0 * 100).rounded())) }
        stage.addSubview(notice)
    }

    private func buildStateView(in root: NSView) {
        stateIcon.contentTintColor = PlayerTheme.secondaryInk
        stateIcon.setAccessibilityElement(false)
        stateTitle.font = PlayerTheme.voiceFont(size: 23)
        stateTitle.textColor = PlayerTheme.ink
        stateDetail.font = .systemFont(ofSize: 13)
        stateDetail.textColor = PlayerTheme.secondaryInk
        stateDetail.alignment = .center
        stateDetail.preferredMaxLayoutWidth = 300
        for (button, action) in [(primaryButton, #selector(primaryTapped)),
                                 (secondaryButton, #selector(secondaryTapped))] {
            button.bezelStyle = .rounded
            button.controlSize = .large
            button.target = self
            button.action = action
        }
        primaryButton.keyEquivalent = "\r"
        stateStack.orientation = .vertical
        stateStack.alignment = .centerX
        stateStack.spacing = 8
        stateStack.setViews([stateIcon, stateBird, stateTitle, stateDetail, primaryButton, secondaryButton], in: .center)
        stateStack.setCustomSpacing(14, after: stateIcon)
        stateStack.setCustomSpacing(22, after: stateBird)
        stateBird.translatesAutoresizingMaskIntoConstraints = false
        stateStack.setCustomSpacing(18, after: stateDetail)
        stateStack.wantsLayer = true
        stateStack.isHidden = true
        stateStack.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(stateStack)
        NSLayoutConstraint.activate([
            stateStack.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            stateStack.centerYAnchor.constraint(equalTo: stage.centerYAnchor, constant: -10),
            stateStack.widthAnchor.constraint(equalToConstant: 320),
            stateBird.widthAnchor.constraint(equalToConstant: 130),
            stateBird.heightAnchor.constraint(equalToConstant: 92),
            stateDetail.widthAnchor.constraint(equalToConstant: 300),
        ])
        setupGuide.isHidden = true
        setupGuide.onConnect = { [weak self] in self?.onConnect?($0) }
        root.addSubview(setupGuide)
        setupBird.isHidden = true
        setupGuide.onMood = { [weak self] mood in
            guard let bird = self?.setupBird, bird.mood != mood else { return }
            bird.setMood(mood)
            if mood == .singing { bird.chirp() }
        }
        root.addSubview(setupBird)
        NSLayoutConstraint.activate([
            setupGuide.topAnchor.constraint(equalTo: root.topAnchor, constant: 88),
            setupGuide.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 28),
            setupGuide.widthAnchor.constraint(equalToConstant: 344),
        ])
    }

    private func buildControls(in root: NSView) {
        controls.frame = NSRect(x: 0, y: 518, width: 400, height: 102)
        root.addSubview(controls)
        for label in [elapsedLabel, remainingLabel] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            label.textColor = PlayerTheme.secondaryInk
            controls.addSubview(label)
        }
        elapsedLabel.frame = NSRect(x: 16, y: 10, width: 44, height: 15)
        remainingLabel.frame = NSRect(x: 340, y: 10, width: 44, height: 15)
        remainingLabel.alignment = .right
        progress.frame = NSRect(x: 60, y: 9, width: 280, height: 16)
        progress.setAccessibilityLabel("Playback position")
        progress.setAccessibilityHelp("Use the arrow keys to seek, or drag to preview a position.")
        progress.onPreview = { [weak self] in self?.previewScrub($0) }
        progress.onCommit = { [weak self] fraction in
            guard let duration = self?.engine?.nowPlaying?.durationMs, duration > 0 else { return }
            self?.onSeek?(Int(fraction * Double(duration)))
        }
        controls.addSubview(progress)

        let middle: CGFloat = 57
        for (button, x, action) in [
            (queueButton, 18, #selector(queueTapped)),
            (shuffleButton, 56, #selector(shuffleTapped)),
            (previousButton, 117, #selector(previousTapped)),
            (playButton, 177, #selector(playTapped)),
            (nextButton, 247, #selector(nextTapped)),
            (repeatButton, 308, #selector(repeatTapped)),
            (deviceButton, 346, #selector(deviceTapped)),
        ] as [(IconButton, CGFloat, Selector)] {
            place(button, at: NSPoint(x: x, y: middle - button.frame.height / 2), in: controls, action: action)
        }
    }

    private func place(_ button: IconButton, at origin: NSPoint, in parent: NSView, action: Selector) {
        button.setFrameOrigin(origin)
        button.target = self
        button.action = action
        parent.addSubview(button)
    }

    // MARK: Lifecycle

    override func viewWillAppear() {
        super.viewWillAppear()
        reload()
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateProgress(over: 0.5) }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        refreshTimer?.invalidate()
        refreshTimer = nil
        matchPopover?.performClose(nil)
        matchPopover = nil
        setSheet(nil, animated: false)
    }

    private var isVisible: Bool { isViewLoaded && view.window?.isVisible == true }

    // MARK: Updating

    /// Brings everything in line with the engine. Lyric rows are only rebuilt
    /// when the lyrics or their appearance changed, so this is safe to call on
    /// every state change without losing the scroll position.
    func reload() {
        guard isViewLoaded, let engine else { return }
        let track = accountState == .ready && !engine.isSuspended ? engine.nowPlaying : nil
        let trackChanged = track?.trackId != shownTrackID
        shownTrackID = track?.trackId
        if trackChanged, undo?.trackID != track?.trackId { undo = nil }
        if trackChanged { matchPopover?.performClose(nil) }

        updateHeader(track, animated: trackChanged && isVisible)
        controls.isHidden = track == nil
        likeButton.isHidden = track == nil
        if track == nil { setSheet(nil, animated: isVisible) }
        updatePlayback()
        updateContent(track, animated: isVisible)
        updateNotice()
    }

    private func updateHeader(_ track: NowPlaying?, animated: Bool) {
        titleLabel.stringValue = track?.title ?? "Lyrbar"
        titleLabel.font = PlayerTheme.voiceFont(size: 16, for: titleLabel.stringValue)
        titleLabel.toolTip = track?.title
        artistLabel.stringValue = track?.artist
            ?? (accountState == .ready ? "Spotify lyrics in the menu bar" : "Set up Spotify to begin")
        if animated {
            let offset = CGSize(width: 18 * skipDirection, height: 0)
            PlayerTheme.enter(titleLabel, offset: offset)
            PlayerTheme.enter(artistLabel, offset: offset, delay: 0.03)
        }
        cover.setAccessibilityLabel(track.map { "Album artwork for \($0.album)" } ?? "Lyrbar")
        loadArtwork(track?.artworkURL)
    }

    /// The previous cover stays until the next one is ready, so skipping
    /// crossfades between covers instead of blinking through a placeholder.
    private func loadArtwork(_ url: String?) {
        guard url != artworkURL || url == nil else { return }
        artworkTask?.cancel()
        artworkURL = url
        guard let url else { return showArtwork(nil) }
        if let cached = ArtworkLoader.shared.cached(url) { return showArtwork(cached) }
        artworkTask = Task { [weak self] in
            let artwork = await ArtworkLoader.shared.load(url)
            guard let self, !Task.isCancelled, self.artworkURL == url else { return }
            // Let a failed download be tried again on the next update.
            if artwork == nil { self.artworkURL = nil }
            self.showArtwork(artwork)
        }
    }

    private func showArtwork(_ artwork: Artwork?) {
        let animated = isVisible
        if animated {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.6
            cover.layer?.add(fade, forKey: "cover")
        }
        cover.image = artwork?.image ?? Self.placeholder
        cover.imageScaling = artwork == nil ? .scaleNone : .scaleProportionallyUpOrDown
        background.show(artwork, animated: animated)
        updateColors()
    }

    private var accent: NSColor {
        let palette = background.palette
        return PlayerTheme.dynamic(light: palette.accent(dark: false).nsColor,
                                   dark: palette.accent(dark: true).nsColor)
    }

    private func updateColors() {
        let palette = background.palette
        progress.tint = accent
        let ground = PlayerTheme.dynamic(light: palette.surface(dark: false).nsColor,
                                         dark: palette.surface(dark: true).nsColor)
        lyrics.ground = ground
        stateBird.ground = ground
        setupBird.ground = ground
        playButton.tint = ground
        cover.layer?.backgroundColor = view.resolved(PlayerTheme.fill)
        timingChip.layer?.backgroundColor = view.resolved(PlayerTheme.dynamic(
            light: NSColor(white: 1, alpha: 0.92), dark: NSColor(white: 0.2, alpha: 0.95)))
        updateToggles()
    }

    /// Play state, device, toggles, queue and position; never touches lyric rows.
    func updatePlayback() {
        guard isViewLoaded, let engine else { return }
        let playing = engine.nowPlaying?.isPlaying ?? false
        playButton.setSymbol(playing ? "pause.fill" : "play.fill", label: playing ? "Pause" : "Play",
                             animated: isVisible)
        updateToggles()
        updateProgress(over: 0)
        updateTiming()
        syncFill()
        queueSheet.showQueue(engine.queue, accent: accent)
        if let device = engine.nowPlaying?.device {
            deviceButton.setSymbol(SpotifyClient.Device.symbolName(for: device.type),
                                   label: "Playing on \(device.name)")
            deviceSheet.setVolume(device.supportsVolume ? device.volumePercent : nil)
        }
    }

    private func updateToggles() {
        guard let engine else { return }
        func style(_ button: IconButton, on: Bool, name: String) {
            button.tint = on ? accent : PlayerTheme.tertiaryInk
            button.setAccessibilityValue(on ? "on" : "off")
            button.toolTip = "\(name): \(on ? "on" : "off")"
        }
        let track = engine.nowPlaying
        style(shuffleButton, on: track?.shuffle == true, name: "Shuffle")
        let mode = track?.repeatMode ?? .off
        repeatButton.setSymbol(mode == .track ? "repeat.1" : "repeat", label: "Repeat")
        style(repeatButton, on: mode != .off, name: "Repeat")
        if mode == .track { repeatButton.setAccessibilityValue("this song") }
        let liked = engine.isLiked == true
        likeButton.setSymbol(liked ? "heart.fill" : "heart",
                             label: liked ? "Remove from Liked Songs" : "Add to Liked Songs")
        likeButton.tint = liked ? accent : PlayerTheme.secondaryInk
        queueButton.tint = openSheet == .queue ? accent : PlayerTheme.secondaryInk
        deviceButton.tint = openSheet == .devices ? accent : PlayerTheme.secondaryInk
    }

    private func updateProgress(over duration: TimeInterval) {
        guard let engine, let track = engine.nowPlaying, track.durationMs > 0,
              !progress.isUserScrubbing else { return }
        let position = max(0, min(engine.playbackPosition(), track.durationMs))
        // Aim the bar at where playback will be when the movement ends.
        let ahead = track.isPlaying ? Int(duration * 1000) : 0
        progress.update(fraction: Double(min(position + ahead, track.durationMs)) / Double(track.durationMs),
                        over: duration)
        elapsedLabel.stringValue = playbackTimeDescription(position)
        remainingLabel.stringValue = "−" + playbackTimeDescription(track.durationMs - position)
        progress.setAccessibilityValueDescription(
            "\(playbackTimeDescription(position)) of \(playbackTimeDescription(track.durationMs))")
    }

    private func previewScrub(_ fraction: Double) {
        guard let duration = engine?.nowPlaying?.durationMs, duration > 0 else { return }
        let position = Int(fraction * Double(duration))
        elapsedLabel.stringValue = playbackTimeDescription(position)
        remainingLabel.stringValue = "−" + playbackTimeDescription(duration - position)
    }

    // MARK: Lyrics and states

    private func updateContent(_ track: NowPlaying?, animated: Bool) {
        guard let engine else { return }
        lyrics.followsAutomatically = UISettings.shared.followLyrics
        guard let track else {
            showLyrics(nil, animated: false)
            showEmptyState()
            return
        }
        if !engine.lines.isEmpty {
            hideState()
            showLyrics(engine.current, animated: animated)
        } else if let current = engine.current, current.plain != nil {
            hideState()
            showLyrics(current, animated: animated)
        } else if engine.isLoadingLyrics {
            showLyrics(nil, animated: false)
            showState(mood: .searching, title: "Finding the words",
                      detail: "Looking up \(track.title)…")
        } else {
            showLyrics(nil, animated: false)
            let hasAlternatives = !engine.candidates.isEmpty
            let failed = engine.lyricsLookupFailed
            showState(mood: .puzzled,
                      title: failed ? "Can’t reach the lyrics" : "No words for this one",
                      detail: failed ? "The lyrics service doesn’t answer. Lyrbar keeps trying while this song plays. Humming is fine."
                        : hasAlternatives ? "None of the lyrics found fit well, but you can pick one yourself."
                        : "Hum along, search again, or try another source in Settings.",
                      primary: hasAlternatives ? "Choose a Match…" : "Search Again",
                      primaryAction: { [weak self] in
                          hasAlternatives ? self?.showMatchPicker() : self?.onReloadLyrics?()
                      },
                      secondary: "Lyrics Settings…",
                      secondaryAction: { [weak self] in self?.onShowSettings?(.lyrics) })
        }
        updateTiming()
    }

    private func showLyrics(_ result: LyricsResult?, animated: Bool) {
        guard let engine else { return }
        let settings = UISettings.shared
        let key = result.map {
            "\(engine.nowPlaying?.trackId ?? "")|\($0.fingerprint)|\(settings.lyricFontSize)|\(settings.lyricAlignment.rawValue)"
        }
        lyrics.isHidden = result == nil
        guard key != lyricsKey else {
            highlight(engine.currentLineIndex)
            return
        }
        lyricsKey = key
        lastFill = nil
        guard let result else { return lyrics.clear() }
        let size = CGFloat(settings.lyricFontSize)
        if result.synced {
            lyrics.showSynced(result.lines, textSize: size, alignment: settings.lyricAlignment.appKitValue)
            lyrics.setCurrent(engine.currentLineIndex, animated: false)
            syncFill()
        } else {
            lyrics.showPlain(result.plain ?? "", textSize: size, alignment: settings.lyricAlignment.appKitValue)
        }
        if animated { lyrics.enter(direction: skipDirection) }
        skipDirection = 1
    }

    func highlight(_ index: Int?) {
        guard isViewLoaded else { return }
        lyrics.setCurrent(index, animated: isVisible)
        syncFill()
    }

    /// Restarts the fill only when playback no longer matches what is running.
    private func syncFill() {
        guard isViewLoaded, let engine, let track = engine.nowPlaying,
              let index = engine.currentLineIndex, index == lyrics.currentIndex,
              let window = engine.currentLineSingingWindow() else {
            if lastFill != nil { lyrics.setFill(nil) }
            lastFill = nil
            return
        }
        let position = engine.position()
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastFill, last.index == index, last.isPlaying == track.isPlaying {
            let expected = last.position + (track.isPlaying ? Int((now - last.at) * 1000) : 0)
            if abs(expected - position) < 250 { return }
        }
        lastFill = (index, track.isPlaying, position, now)
        let duration = LyricFill.singingDuration(windowMs: window.endMs - window.startMs,
                                                 characters: engine.lines[index].text.count)
        lyrics.setFill(LyricFill(
            // Negative while the line is on display but not sung yet.
            progress: min(1, Double(position - window.startMs) / 1000 / duration),
            duration: duration, isPlaying: track.isPlaying))
    }

    private func showEmptyState() {
        guard let engine else { return }
        guard accountState == .ready else { return showAccountState() }
        switch engine.state {
        case .suspended:
            showState(mood: .sleeping, title: "Taking a nap",
                      detail: "Nothing has played for ten minutes. Lyrbar peeks every two minutes and wakes up when the music does.",
                      primary: "Wake Up", primaryAction: { [weak self] in self?.onResume?() },
                      secondary: "Open Spotify", secondaryAction: { [weak self] in self?.onOpenSpotify?() })
        case .connecting:
            showState(mood: .searching, title: "Connecting to Spotify",
                      detail: "Looking for what is playing…",
                      primary: "Retry", primaryAction: { [weak self] in self?.onRetry?() })
        case .failed(let issue), .stale(_, let issue):
            showIssueState(issue)
        default:
            showState(mood: .idle, title: "It’s quiet in here",
                      detail: "Play something on Spotify and sing along. Any device works.",
                      primary: "Open Spotify", primaryAction: { [weak self] in self?.onOpenSpotify?() },
                      secondary: "Check Again", secondaryAction: { [weak self] in self?.onRetry?() })
        }
    }

    private func showAccountState() {
        let settings = { [weak self] in self?.onShowSettings?(.account); return () }
        switch accountState {
        case .needsClientID:
            stateStack.isHidden = true
            setupGuide.isHidden = false
            setupBird.isHidden = false
        case .needsLogin:
            showState(mood: .idle, title: "Connect Spotify",
                      detail: "Lyrbar needs access to playback to show lyrics in time.",
                      primary: "Log In to Spotify…", primaryAction: { [weak self] in self?.onLogin?() },
                      secondary: "Account Settings…", secondaryAction: settings)
        case .needsReauthorization:
            showState(mood: .puzzled, title: "Reconnect Spotify",
                      detail: "Your authorization is missing or no longer covers what Lyrbar needs.",
                      primary: "Reconnect Spotify…", primaryAction: { [weak self] in self?.onLogin?() },
                      secondary: "Account Settings…", secondaryAction: settings)
        case .authorizing:
            showState(mood: .searching, title: "Finish in your browser",
                      detail: "Approve access within three minutes.",
                      primary: "Cancel Login", primaryAction: { [weak self] in self?.onCancelLogin?() })
        case .storageFailure(let issue):
            showState(symbol: "key.slash", title: issue.title, detail: issue.message,
                      primary: "Open Account Settings…", primaryAction: settings)
        case .ready:
            break
        }
    }

    private func showIssueState(_ issue: UserFacingIssue) {
        let section: PreferencesSection?
        switch issue.category {
        case .authentication, .credentialStorage: section = .account
        case .storage: section = .libraryPrivacy
        default: section = nil
        }
        showState(symbol: "exclamationmark.triangle", title: issue.title, detail: issue.message,
                  primary: issue.recoveryTitle, primaryAction: { [weak self] in self?.recover(from: issue) },
                  secondary: "Open Settings…",
                  secondaryAction: { [weak self] in self?.onShowSettings?(section) })
    }

    private func showState(symbol: String = "", mood: LyrebirdView.Mood? = nil, title: String, detail: String,
                           primary: String? = nil, primaryAction: (() -> Void)? = nil,
                           secondary: String? = nil, secondaryAction: (() -> Void)? = nil) {
        setupGuide.isHidden = true
        setupBird.isHidden = true
        self.primaryAction = primaryAction
        self.secondaryAction = secondaryAction
        let changed = stateStack.isHidden || stateTitle.stringValue != title
        stateIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 30, weight: .medium))
        stateIcon.isHidden = mood != nil
        stateBird.isHidden = mood == nil
        if let mood { stateBird.setMood(mood) }
        stateTitle.stringValue = title
        stateDetail.stringValue = detail
        for (button, label) in [(primaryButton, primary), (secondaryButton, secondary)] {
            button.title = label ?? ""
            button.isHidden = label == nil
        }
        stateStack.isHidden = false
        if changed, isVisible {
            stage.layoutSubtreeIfNeeded()
            PlayerTheme.enter(stateStack, offset: CGSize(width: 0, height: 10))
        }
    }

    private func hideState() {
        stateStack.isHidden = true
        setupGuide.isHidden = true
        setupBird.isHidden = true
    }

    // MARK: Notices

    private func recover(from issue: UserFacingIssue) {
        issue.category == .authentication ? onLogin?() : onRetry?()
    }

    private func updateNotice() {
        guard let engine else { return }
        let area = NSRect(x: 12, y: 0, width: 376, height: stage.bounds.height - 8)
        if engine.nowPlaying != nil, accountState == .ready {
            switch engine.state {
            case .stale(_, let issue), .failed(let issue):
                notice.show("\(issue.title). \(issue.message)", actionTitle: issue.recoveryTitle, in: area) {
                    [weak self] in self?.recover(from: issue)
                }
                return
            default: break
            }
        }
        if undo != nil {
            notice.show("Lyrics excluded for this song.", actionTitle: "Undo", in: area) {
                [weak self] in self?.undoWrongLyrics()
            }
            return
        }
        notice.isHidden = true
    }

    // MARK: Timing

    private func updateTiming() {
        guard let engine else { return }
        let seconds = Double(engine.currentOffsetMs) / 1000
        timingLabel.stringValue = seconds == 0 ? "0.0 s"
            : String(format: "%@%.1f s", seconds > 0 ? "+" : "−", abs(seconds))
        timingLabel.setAccessibilityLabel("Lyric timing for this song")
        timingChip.isHidden = engine.lines.isEmpty || openSheet != nil
    }

    private func updateTimingChip(pointer: NSPoint?) {
        let inside = pointer.map { stage.frame.contains($0) } ?? false
        let alpha: CGFloat = inside ? 1 : 0
        guard timingChip.alphaValue != alpha else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            timingChip.animator().alphaValue = alpha
        }
    }

    @objc private func laterTapped() { onNudgeTiming?(-100); updateTiming() }
    @objc private func earlierTapped() { onNudgeTiming?(100); updateTiming() }

    // MARK: Sheets

    func setSheet(_ sheet: Sheet?, animated: Bool) {
        guard isViewLoaded, sheet != openSheet else { return }
        openSheet = sheet
        updateToggles()
        updateTiming()
        let motion = animated && !PlayerTheme.reduceMotion
        for (kind, sheetView) in [(Sheet.queue, queueSheet), (.devices, deviceSheet)] {
            let shown = kind == sheet
            guard shown == sheetView.isHidden else { continue }
            let resting = NSRect(x: 8, y: 20, width: 384, height: 426)
            let lowered = resting.offsetBy(dx: 0, dy: motion ? 440 : 0)
            if shown {
                sheetView.isHidden = false
                sheetView.alphaValue = motion ? 1 : 0
                sheetView.frame = lowered
                sheetView.layoutSubtreeIfNeeded()
                if motion { sheetView.enterRows() }
            }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = animated ? (shown ? 0.5 : 0.32) : 0
                context.timingFunction = PlayerTheme.easeOut
                sheetView.animator().frame = shown ? resting : lowered
                sheetView.animator().alphaValue = shown || motion ? 1 : 0
            }, completionHandler: { [weak self, weak sheetView] in
                MainActor.assumeIsolated {
                    if self?.openSheet != kind { sheetView?.isHidden = true }
                }
            })
            if !shown, !animated { sheetView.isHidden = true }
        }
        recede(sheet != nil, animated: motion)
    }

    /// Lyrics step back behind an open sheet.
    private func recede(_ away: Bool, animated: Bool) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? (away ? 0.16 : 0.35) : 0
            lyrics.animator().alphaValue = away ? 0 : 1
            stateStack.animator().alphaValue = away ? 0 : 1
        }
        guard let layer = lyrics.layer else { return }
        let x = lyrics.bounds.midX, y = lyrics.bounds.midY
        let target = away && !PlayerTheme.reduceMotion ? CATransform3DTranslate(CATransform3DScale(
            CATransform3DMakeTranslation(x, y, 0), 0.93, 0.93, 1), -x, -y, 0) : CATransform3DIdentity
        if animated {
            let scale = PlayerTheme.spring("sublayerTransform")
            scale.fromValue = layer.presentation()?.sublayerTransform ?? layer.sublayerTransform
            scale.toValue = target
            layer.add(scale, forKey: "recede")
        }
        withoutLayerAnimations(on: lyrics) { layer.sublayerTransform = target }
    }

    private func withoutLayerAnimations(on view: NSView, _ changes: () -> Void) {
        view.withoutLayerAnimations(changes)
    }

    /// `nil` shows the loading text.
    func showDevices(_ devices: [SpotifyClient.Device]?) {
        guard isViewLoaded else { return }
        deviceSheet.showDevices(devices, accent: accent) { [weak self] id in self?.onSelectDevice?(id) }
        if openSheet == .devices, devices != nil { deviceSheet.enterRows() }
    }

    // MARK: Matches

    private func showMatchPicker() {
        guard let engine, let trackID = engine.nowPlaying?.trackId else { return }
        matchPopover?.performClose(nil)
        let candidates = engine.candidates
        let controller = MatchPickerController(candidates: candidates,
                                               selectedIndex: engine.candidateIndex,
                                               canUndo: undo != nil && undo?.trackID == engine.nowPlaying?.trackId)
        let picker = NSPopover()
        picker.behavior = .transient
        picker.contentViewController = controller
        func closing(_ action: @escaping () -> Void) -> () -> Void {
            { [weak picker] in
                picker?.performClose(nil)
                action()
            }
        }
        controller.onSelect = { [weak self, weak picker] index in
            picker?.performClose(nil)
            guard candidates.indices.contains(index) else { return }
            self?.onSelectMatch?(trackID, candidates[index].fingerprint)
        }
        controller.onWrong = closing { [weak self] in
            guard self?.engine?.nowPlaying?.trackId == trackID else { return }
            self?.rejectCurrentMatch()
        }
        controller.onUndo = closing { [weak self] in self?.undoWrongLyrics() }
        controller.onReload = closing { [weak self] in self?.onReloadLyrics?() }
        controller.onSettings = closing { [weak self] in self?.onShowSettings?(.lyrics) }
        matchPopover = picker
        picker.show(relativeTo: moreButton.bounds, of: moreButton, preferredEdge: .maxY)
    }

    /// Also used by the quick menu, so the change can be undone here either way.
    func rejectCurrentMatch() {
        guard let trackID = engine?.nowPlaying?.trackId, let current = engine?.current,
              onTrash?() == true else { return }
        undo = (trackID, current.fingerprint)
        updateNotice()
    }

    private func undoWrongLyrics() {
        guard let undo, undo.trackID == engine?.nowPlaying?.trackId,
              onUndoWrongLyrics?(undo.trackID, undo.fingerprint) == true else { return }
        self.undo = nil
        updateNotice()
    }

    // MARK: Actions

    @objc private func primaryTapped() { primaryAction?() }
    @objc private func secondaryTapped() { secondaryAction?() }
    @objc private func previousTapped() { skipDirection = -1; onPrevious?() }
    @objc private func nextTapped() { skipDirection = 1; onNext?() }
    @objc private func playTapped() { onPlayPause?() }
    @objc private func shuffleTapped() {
        shuffleButton.pop()
        onShuffle?(engine?.nowPlaying?.shuffle != true)
    }
    @objc private func repeatTapped() {
        repeatButton.pop()
        onRepeat?((engine?.nowPlaying?.repeatMode ?? .off).next)
    }
    @objc private func likeTapped() {
        let liking = engine?.isLiked != true
        likeButton.pop()
        if liking {
            likeButton.tint = accent
            likeButton.burst()
        }
        onLike?(liking)
    }
    @objc private func queueTapped() {
        if openSheet != .queue { engine?.refreshQueue() }
        setSheet(openSheet == .queue ? nil : .queue, animated: true)
    }
    @objc private func deviceTapped() {
        let opening = openSheet != .devices
        if opening { showDevices(nil) }
        setSheet(opening ? .devices : nil, animated: true)
        if opening { onRequestDevices?() }
    }

    @objc private func moreTapped() {
        let menu = NSMenu()
        func add(_ title: String, _ symbol: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            menu.addItem(item)
        }
        if engine?.nowPlaying != nil, accountState == .ready {
            // With following switched off nothing else leads back to the line.
            if !UISettings.shared.followLyrics, !(engine?.lines.isEmpty ?? true) {
                add("Go to Current Lyric", "text.line.first.and.arrowtriangle.forward", #selector(returnTapped))
            }
            add("Fix Lyrics…", "text.magnifyingglass", #selector(fixTapped))
            add("Copy Song Link", "link", #selector(copyTapped))
            add("Open Spotify", "arrow.up.forward.app", #selector(openSpotifyTapped))
            menu.addItem(.separator())
        }
        add("Settings…", "gearshape", #selector(settingsTapped))
        add("Quit Lyrbar", "power", #selector(quitTapped))
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.maxY + 6), in: moreButton)
    }
    @objc private func returnTapped() { lyrics.resumeFollowing() }
    @objc private func fixTapped() { showMatchPicker() }
    @objc private func copyTapped() { _ = onCopySongLink?() }
    @objc private func openSpotifyTapped() { onOpenSpotify?() }
    @objc private func settingsTapped() { onShowSettings?(nil) }
    @objc private func quitTapped() { onQuit?() }

    /// Space plays or pauses, Command-arrows skip.
    private func handleKey(_ event: NSEvent) -> Bool {
        guard engine?.nowPlaying != nil, accountState == .ready else { return false }
        let command = event.modifierFlags.contains(.command)
        switch event.keyCode {
        case 49 where !command: playTapped()
        case 123 where command: previousTapped()
        case 124 where command: nextTapped()
        default: return false
        }
        return true
    }

    func applyAppearancePreferences() {
        guard isViewLoaded else { return }
        reload()
    }

#if DEBUG
    var lyricsListForTesting: LyricsListView { lyrics }
#endif
}

/// Clips the player to its rounded shape and reports pointer and key events
/// that no control handled.
private final class PlayerRootView: FlippedView {
    var onKey: ((NSEvent) -> Bool)?
    var onHover: ((NSPoint?) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = PlayerTheme.panelRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = resolved(PlayerTheme.hairline)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        if onKey?(event) != true { super.keyDown(with: event) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { report(event) }
    override func mouseMoved(with event: NSEvent) { report(event) }
    override func mouseExited(with event: NSEvent) { onHover?(nil) }
    private func report(_ event: NSEvent) { onHover?(convert(event.locationInWindow, from: nil)) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.borderColor = resolved(PlayerTheme.hairline)
    }
}
