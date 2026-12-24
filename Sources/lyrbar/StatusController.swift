import AppKit

@MainActor
final class StatusController: NSObject, LyricsEngineDelegate {
    private enum PlaybackCommand {
        case previous
        case play
        case pause
        case next
    }

    private enum InteractiveAction {
        case playback(PlaybackCommand, trackID: String)
        case seek(milliseconds: Int, trackID: String)
        case shuffle(Bool)
        case repeatMode(RepeatMode)
        case volume(Int)
        case like(Bool, trackID: String)
        case deviceList
        case deviceTransfer(id: String)
    }

    private struct FailedInteractiveAction {
        var action: InteractiveAction
        var issue: UserFacingIssue
        var accountGeneration: UInt64
    }

    private enum MenuLayout {
        static let width: CGFloat = 320
        static let titleWidth: CGFloat = 266
    }

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let auth = SpotifyAuth()
    private lazy var client = SpotifyClient(auth: auth)
    private lazy var engine = LyricsEngine(client: client)

    private lazy var player = PlayerViewController(engine: engine)
    private lazy var panel = PlayerPanelPresenter(contentViewController: player)
    private lazy var preferencesController = PreferencesController()

    private let statusLine = StatusLineView()
    private let resizeGrip = StatusResizeGrip()
    private lazy var fitter = StatusItemFitter(statusItem: statusItem)
    private lazy var autoSync = AutoSync(engine: engine)
    private var statusText = "♪ lyrbar"
    private var statusItemObservers: [NSObjectProtocol] = []
    private var isImporting = false
    private var latestLibraryProgress: LibraryProgress?
    private var resolvedAccountState: PlayerAccountState = .needsClientID
    private var tokenStoreObserver: NSObjectProtocol?
    private var loginTask: Task<Void, Never>?
    private var accountGeneration: UInt64 = 0
    private var interactiveActionSequence: UInt64 = 0
    private var interactiveActionTasks: [UInt64: Task<Void, Never>] = [:]
    private var lastFailedInteractiveAction: FailedInteractiveAction?

    private final class MenuSectionHeaderView: NSView {
        init(_ title: String) {
            super.init(frame: NSRect(x: 0, y: 0, width: MenuLayout.width, height: 24))
            let label = NSTextField(labelWithString: title.uppercased())
            label.font = .systemFont(ofSize: 10, weight: .semibold)
            label.textColor = .tertiaryLabelColor
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
                label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
                label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            ])
        }
        required init?(coder: NSCoder) { fatalError() }
    }

    // MARK: Start

    func start() {
        tokenStoreObserver = NotificationCenter.default.addObserver(
            forName: TokenStore.didEncounterErrorNotification,
            object: TokenStore.shared,
            queue: .main
        ) { [weak self] note in
            guard let error = note.userInfo?[TokenStore.errorUserInfoKey]
                    as? TokenStoreError else { return }
            let isNonfatalCleanupIssue: Bool
            switch error {
            case .legacyFileCleanupFailed, .legacyFileInvalid:
                isNonfatalCleanupIssue = true
            default:
                isNonfatalCleanupIssue = false
            }
            guard isNonfatalCleanupIssue else { return }
            Task { @MainActor in
                self?.showAlert(for: UserFacingIssue.from(error))
            }
        }
        engine.delegate = self
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityIdentifier("lyrbar-status-item")
        }
        observeStatusItem()
        panel.onVisibilityChange = { [weak self] shown in
            // AppKit clears the highlight when the click ends, so set it after.
            DispatchQueue.main.async { self?.statusItem.button?.highlight(shown) }
        }
        resizeGrip.onResize = { [weak self] pointer, grab, finished in
            self?.resizeItem(pointer: pointer, grabOffset: grab, finished: finished)
        }
        player.onSeek = { [weak self] ms in self?.performSeek(to: ms) }
        player.onShuffle = { [weak self] in self?.executeInteractiveAction(.shuffle($0)) }
        player.onRepeat = { [weak self] in self?.executeInteractiveAction(.repeatMode($0)) }
        player.onVolume = { [weak self] in self?.executeInteractiveAction(.volume($0)) }
        player.onLike = { [weak self] in self?.performLike($0) }
        player.onRequestDevices = { [weak self] in self?.executeInteractiveAction(.deviceList) }
        player.onSelectDevice = { [weak self] in
            self?.executeInteractiveAction(.deviceTransfer(id: $0))
        }
        player.onNudgeTiming = { [weak self] delta in
            guard let self else { return }
            // A correction by ear continues from what is on screen and then stays.
            self.engine.setOffset(self.engine.currentOffsetMs + self.engine.autoOffsetMs + delta)
            self.autoSync.update()
            self.player.updatePlayback()
            self.refreshPreferences()
        }
        player.onQuit = { [weak self] in self?.menuQuit() }
        player.onSelectMatch = { [weak self] trackID, fingerprint in
            self?.engine.selectCandidate(fingerprint: fingerprint, trackID: trackID)
        }
        player.onTrash = { [weak self] in
            self?.engine.trashCurrent() ?? false
        }
        player.onUndoWrongLyrics = { [weak self] trackID, fingerprint in
            self?.engine.restoreRejected(trackID: trackID, fingerprint: fingerprint) ?? false
        }
        player.onReloadLyrics = { [weak self] in self?.engine.reload() }
        player.onResume = { [weak self] in self?.engine.resume() }
        player.onPrevious = { [weak self] in
            self?.performPlayback(.previous)
        }
        player.onNext = { [weak self] in
            self?.performPlayback(.next)
        }
        player.onPlayPause = { [weak self] in
            guard let self else { return }
            let playing = self.engine.nowPlaying?.isPlaying ?? false
            self.performPlayback(playing ? .pause : .play)
        }
        player.onCopySongLink = { [weak self] in self?.copyCurrentSongLink() ?? false }
        player.onShowSettings = { [weak self] section in
            self?.showPreferences(section: section)
        }
        player.onLogin = { [weak self] in self?.beginLogin() }
        player.onCancelLogin = { [weak self] in self?.cancelLogin() }
        player.onConnect = { [weak self] id in
            guard let self else { return }
            self.saveClientID(id)
            if self.currentAccountState == .needsLogin { self.beginLogin() }
        }
        panel.staysOpen = { [weak self] in
            switch self?.currentAccountState {
            case .needsClientID, .needsLogin, .authorizing: return true
            default: return false
            }
        }
        player.onOpenSpotify = { Self.openSpotify() }
        player.onRetry = { [weak self] in self?.retryLastInteractiveActionOrPoll() }
        configurePreferences()
        refreshAccountState()
        if currentAccountState == .needsClientID {
            // Nobody would notice a new symbol in the menu bar. Wait until macOS
            // has placed it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.menuSetUp() }
        }
    }

    private func configurePreferences() {
        preferencesController.onAppearanceChanged = { [weak self] in
            self?.player.applyAppearancePreferences()
            self?.refreshStatusLine()
        }
        preferencesController.onWidthChanged = { [weak self] _ in self?.refreshStatusLine() }
        preferencesController.onProviderChanged = { [weak self] kind in
            guard !LibraryBuilder.shared.isRunning else {
                self?.refreshPreferences()
                return
            }
            Settings.shared.provider = kind
            self?.engine.reload()
        }
        preferencesController.onGlobalOffsetChanged = { [weak self] value in
            self?.engine.setGlobalOffset(value)
        }
        preferencesController.onSongOffsetChanged = { [weak self] value in
            self?.engine.setOffset(value)
            self?.autoSync.update()
        }
        preferencesController.onAutoSyncChanged = { [weak self] in self?.autoSync.update() }
        autoSync.onChange = { [weak self] in
            guard let self else { return }
            self.preferencesController.autoSyncStatus = self.autoSync.status.text
        }
        preferencesController.onBuildLibrary = { [weak self] in self?.menuBuildLibrary() }
        preferencesController.onPauseLibrary = { [weak self] in
            self?.toggleLibraryPause()
        }
        preferencesController.onCancelLibrary = { [weak self] in
            self?.cancelLibraryImport()
        }
        preferencesController.onClearLibrary = { [weak self] in
            guard let self else { return }
            self.engine.prepareForLibraryClear()
            do {
                try LyricsStore.shared.clearAllReportingErrors()
            } catch {
                self.present(error, asAlert: true)
            }
            // Keep the current in-memory lyric visible; the cleared library is
            // not immediately repopulated by an automatic network reload. A
            // cleanup warning can still mean the logical rows were deleted.
            self.refreshPreferences()
        }
        preferencesController.onRejectedMatchesChanged = { [weak self] in
            self?.engine.refreshFromStore()
            self?.player.reload()
        }
        preferencesController.onDeleteAllData = { [weak self] in
            self?.deleteAllLocalData() ?? false
        }
        preferencesController.onSaveClientID = { [weak self] clientID in
            self?.saveClientID(clientID)
        }
        preferencesController.onLogin = { [weak self] in self?.beginLogin() }
        preferencesController.onLogout = { [weak self] in self?.menuLogout() }
        preferencesController.onCancelLogin = { [weak self] in self?.cancelLogin() }
        preferencesController.onRetryAccountStorage = { [weak self] in
            self?.refreshAccountState()
        }
        preferencesController.onHelp = { [weak self] in self?.menuHelp() }
    }

    /// Reflects login state in the bar and starts/stops the engine.
    private func refreshAccountState() {
        if Settings.shared.clientId?.isEmpty != false {
            setAccountState(.needsClientID)
            engine.stop()
            render("♪ lyrbar — click to set up")
        } else {
            do {
                if try auth.hasStoredCredentials() {
                    if Settings.shared.authorizationIsCurrent {
                        setAccountState(.ready)
                        render("♪ lyrbar — connecting…")
                        engine.start()
                    } else {
                        setAccountState(.needsReauthorization)
                        engine.stop()
                        render("♪ lyrbar — click to update Spotify access")
                    }
                } else {
                    setAccountState(.needsLogin)
                    engine.stop()
                    render("♪ lyrbar — click to log in")
                }
            } catch {
                let issue = UserFacingIssue.from(error)
                setAccountState(.storageFailure(issue))
                engine.stop()
                render("⚠︎ \(issue.title)")
            }
        }
        if panel.isShown { player.reload() }
        refreshPreferences()
    }

    private var currentAccountState: PlayerAccountState {
        resolvedAccountState
    }

    private func setAccountState(_ state: PlayerAccountState) {
        if state != resolvedAccountState { invalidateInteractiveActions() }
        if state != .ready, LibraryBuilder.shared.isRunning {
            cancelLibraryImport()
        }
        resolvedAccountState = state
        player.accountState = state
    }

    private func refreshPreferences() {
        guard preferencesController.window?.isVisible == true else { return }
        preferencesController.refresh(accountState: currentAccountState,
                                      currentSongOffset: engine.nowPlaying == nil ? nil : engine.currentOffsetMs,
                                      currentSongTitle: engine.nowPlaying?.title)
        preferencesController.updateLibraryProgress(latestLibraryProgress)
    }

    private func showPreferences(section: PreferencesSection? = nil) {
        panel.close()
        preferencesController.show(section: section,
                                   accountState: currentAccountState,
                                   currentSongOffset: engine.nowPlaying == nil ? nil : engine.currentOffsetMs,
                                   currentSongTitle: engine.nowPlaying?.title)
    }

    private func saveClientID(_ value: String) {
        guard currentAccountState != .authorizing else { return }
        let newValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let oldValue = (Settings.shared.clientId ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard newValue != oldValue else {
            refreshPreferences()
            return
        }

        let hasCredentials: Bool
        do {
            hasCredentials = try auth.hasStoredCredentials()
        } catch {
            present(error, asAlert: true)
            refreshPreferences()
            return
        }

        if hasCredentials {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Change Spotify Client ID?"
            alert.informativeText = "Changing the Client ID disconnects the current Spotify account. You will need to authorize the new developer app."
            alert.addButton(withTitle: "Change and Log Out")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else {
                refreshPreferences()
                return
            }
        }

        invalidateInteractiveActions()
        if hasCredentials {
            do {
                try auth.logout()
            } catch {
                present(error, asAlert: true)
                refreshPreferences()
                return
            }
        }

        Settings.shared.clientId = newValue
        refreshAccountState()
    }

    // MARK: LyricsEngineDelegate

    func engineDidUpdateStatusText(_ text: String) {
        guard !isImporting else { return }   // don't clobber import progress
        render(text)
    }
    func engineDidLoadLyrics() {
        autoSync.update()
        player.reload()
        refreshPreferences()
    }
    func engineDidChangeCurrentLine(_ index: Int?) { player.highlight(index) }
    func engineDidUpdateUpNext(_ upNext: UpNext?) { player.updatePlayback() }
    func engineDidUpdatePlayback() {
        autoSync.update()
        player.updatePlayback()
        refreshStatusLine()
    }
    func engineDidUpdateState(_ state: LyricsEngineState) {
        autoSync.update()
        if synchronizeAccountState(for: state) { return }
        if !state.isProblem { lastFailedInteractiveAction = nil }
        if panel.isShown { player.reload() }
        // Shows or clears the warning beside the current line.
        if !isImporting { refreshStatusLine() }
    }

    /// Authentication failures need to leave the playback-only `.ready` state,
    /// otherwise the popover keeps offering controls that cannot succeed.
    /// Credential-store failures get their own account recovery UI; ordinary
    /// lyrics database failures deliberately remain in the lyrics experience.
    @discardableResult
    private func synchronizeAccountState(for state: LyricsEngineState) -> Bool {
        let issue: UserFacingIssue
        switch state {
        case .failed(let value), .stale(_, let value):
            issue = value
        default:
            return false
        }

        let accountState: PlayerAccountState
        let status: String
        switch issue.category {
        case .authentication:
            if Settings.shared.clientId?.isEmpty != false {
                accountState = .needsClientID
                status = "♪ lyrbar — click to set up"
            } else {
                accountState = .needsReauthorization
                status = "♪ lyrbar — click to reconnect Spotify"
            }
        case .credentialStorage:
            accountState = .storageFailure(issue)
            status = "⚠︎ \(issue.title)"
        default:
            return false
        }

        setAccountState(accountState)
        engine.stop()
        render(status)
        if panel.isShown { player.reload() }
        refreshPreferences()
        return true
    }

    private func performPlayback(_ command: PlaybackCommand) {
        guard let trackID = engine.nowPlaying?.trackId else { return }
        executeInteractiveAction(.playback(command, trackID: trackID))
    }

    private func performSeek(to milliseconds: Int) {
        guard let trackID = engine.nowPlaying?.trackId else { return }
        executeInteractiveAction(.seek(milliseconds: milliseconds, trackID: trackID))
    }

    private func performLike(_ liked: Bool) {
        guard let trackID = engine.nowPlaying?.trackId else { return }
        guard Settings.shared.canModifyLibrary else {
            panel.close()
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Reconnect Spotify to like songs"
            alert.informativeText = "Saving to Liked Songs needs one more Spotify permission. Your current connection keeps working until you approve it."
            alert.addButton(withTitle: "Reconnect…")
            alert.addButton(withTitle: "Not Now")
            if alert.runModal() == .alertFirstButtonReturn { beginLogin() }
            return
        }
        executeInteractiveAction(.like(liked, trackID: trackID))
    }

    /// Shows the outcome of an action right away; polls confirm it later.
    private func showExpectedResult(of action: InteractiveAction) {
        switch action {
        case .playback(.play, _): engine.expectPlaying(true)
        case .playback(.pause, _): engine.expectPlaying(false)
        case .seek(let milliseconds, _): engine.expectSeek(to: milliseconds)
        case .shuffle(let enabled): engine.expectShuffle(enabled)
        case .repeatMode(let mode): engine.expectRepeat(mode)
        case .volume(let percent): engine.expectVolume(percent)
        case .like(let liked, let trackID): engine.setLikedLocally(liked, trackId: trackID)
        case .playback, .deviceList, .deviceTransfer: break
        }
    }

    /// Runs user-initiated Spotify actions with a UI/account generation token.
    /// Only the latest action may publish a result, and no action that started
    /// before logout, login, or a Client ID change can mutate the stopped UI.
    private func executeInteractiveAction(_ action: InteractiveAction) {
        guard currentAccountState == .ready else { return }
        interactiveActionSequence &+= 1
        let sequence = interactiveActionSequence
        let generation = accountGeneration
        lastFailedInteractiveAction = nil
        engine.clearReportedProblem()
        showExpectedResult(of: action)

        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.interactiveActionTasks[sequence] = nil }

            do {
                switch action {
                case .playback(let command, _):
                    switch command {
                    case .previous: try await self.client.previousReportingErrors()
                    case .play: try await self.client.playReportingErrors()
                    case .pause: try await self.client.pauseReportingErrors()
                    case .next: try await self.client.nextReportingErrors()
                    }
                case .seek(let milliseconds, _):
                    try await self.client.seek(toMs: milliseconds)
                case .shuffle(let enabled):
                    try await self.client.setShuffle(enabled)
                case .repeatMode(let mode):
                    try await self.client.setRepeat(mode)
                case .volume(let percent):
                    try await self.client.setVolume(percent)
                case .like(let liked, let trackID):
                    try await self.client.setLiked(liked, trackId: trackID)
                case .deviceList:
                    let devices = try await self.client.devicesReportingErrors()
                    guard self.canPublishInteractiveResult(sequence: sequence,
                                                           generation: generation) else { return }
                    self.player.showDevices(devices)
                    return
                case .deviceTransfer(let id):
                    try await self.client.transferPlaybackReportingErrors(to: id)
                }
                guard self.canPublishInteractiveResult(sequence: sequence,
                                                       generation: generation) else { return }
                self.engine.settle()
                if case .deviceTransfer = action {
                    try await Task.sleep(nanoseconds: 700_000_000)
                    let devices = try await self.client.devicesReportingErrors()
                    guard self.canPublishInteractiveResult(sequence: sequence,
                                                           generation: generation) else { return }
                    self.player.showDevices(devices)
                }
            } catch {
                guard !Task.isCancelled,
                      !(error is CancellationError),
                      self.canPublishInteractiveResult(sequence: sequence,
                                                       generation: generation) else { return }
                let issue = UserFacingIssue.from(error)
                self.lastFailedInteractiveAction = issue.isRetryable
                    ? FailedInteractiveAction(action: action,
                                              issue: issue,
                                              accountGeneration: generation)
                    : nil
                if case .like(let liked, let trackID) = action {
                    self.engine.setLikedLocally(!liked, trackId: trackID)
                }
                if case .deviceList = action { self.player.showDevices([]) }
                // Nothing changed, so show it the way it was.
                if case .playback(.pause, _) = action { self.engine.expectPlaying(true) }
                if case .playback(.play, _) = action { self.engine.expectPlaying(false) }
                AppLog.playback.error("Command failed: \(LyricsEngine.logCode(error), privacy: .public)")
                self.present(error)
                self.engine.discardExpectations()
            }
        }
        interactiveActionTasks[sequence] = task
    }

    private func canPublishInteractiveResult(sequence: UInt64,
                                             generation: UInt64) -> Bool {
        !Task.isCancelled
            && generation == accountGeneration
            && sequence == interactiveActionSequence
            && currentAccountState == .ready
    }

    private func retryLastInteractiveActionOrPoll() {
        guard let failure = lastFailedInteractiveAction,
              failure.accountGeneration == accountGeneration,
              currentEngineIssue == failure.issue,
              canSafelyRetry(failure.action, after: failure.issue) else {
            lastFailedInteractiveAction = nil
            retryCurrentEngineOperation()
            return
        }
        lastFailedInteractiveAction = nil
        executeInteractiveAction(failure.action)
    }

    private func retryCurrentEngineOperation() {
        if let issue = currentEngineIssue,
           issue.category == .providerUnavailable
            || (issue.category == .rateLimited && engine.candidates.isEmpty) {
            engine.reload()
        } else {
            engine.searchAgain()
        }
    }

    private var currentEngineIssue: UserFacingIssue? {
        switch engine.state {
        case .failed(let issue), .stale(_, let issue): return issue
        default: return nil
        }
    }

    private func canSafelyRetry(_ action: InteractiveAction,
                                after issue: UserFacingIssue) -> Bool {
        guard currentAccountState == .ready else { return false }
        switch action {
        case .playback(let command, let trackID):
            guard let nowPlaying = engine.nowPlaying,
                  nowPlaying.trackId == trackID else { return false }
            switch command {
            case .play: return !nowPlaying.isPlaying
            case .pause: return nowPlaying.isPlaying
            case .previous, .next:
                // Skip endpoints are POST requests. If a network response was
                // lost, Spotify may already have advanced; replay only after a
                // definite server rejection that could not execute the action.
                return issue.category == .rateLimited
                    || issue.category == .noActiveDevice
            }
        case .seek(_, let trackID):
            return engine.nowPlaying?.trackId == trackID
        case .like(_, let trackID):
            return engine.nowPlaying?.trackId == trackID
        case .shuffle, .repeatMode, .volume, .deviceList, .deviceTransfer:
            return true
        }
    }

    private func invalidateInteractiveActions() {
        accountGeneration &+= 1
        interactiveActionSequence &+= 1
        lastFailedInteractiveAction = nil
        let tasks = Array(interactiveActionTasks.values)
        interactiveActionTasks.removeAll()
        for task in tasks { task.cancel() }
    }

    private func present(_ error: Error, asAlert: Bool = false) {
        guard !(error is CancellationError) else { return }
        let issue = UserFacingIssue.from(error)
        engine.report(error)
        if panel.isShown { player.reload() }
        guard asAlert else { return }
        showAlert(for: issue)
    }

    private func showAlert(for issue: UserFacingIssue) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = issue.title
        alert.informativeText = issue.message
        alert.runModal()
    }

    // MARK: Rendering

    private func render(_ text: String) {
        statusText = text
        updateStatusItem(animated: true)
    }

    /// Redraws the current line for a new width, play state or problem.
    private func refreshStatusLine() { updateStatusItem(animated: false) }

    private func updateStatusItem(animated: Bool) {
        guard let button = statusItem.button else { return }
        let issue = engine.nowPlaying == nil ? nil : currentEngineIssue
        let text = (issue == nil ? "" : "⚠︎ ") + statusText
        button.setAccessibilityLabel("Lyrbar")
        button.setAccessibilityValue(statusText)
        button.setAccessibilityHelp("Open Lyrbar. Control-click for the menu.")
        button.toolTip = issue.map { "\($0.title). \($0.message)" } ?? statusText

        guard engine.nowPlaying != nil || isImporting else { return showGlyph(in: button) }

        button.image = nil
        button.title = ""
        fitter.show(preferred: CGFloat(Settings.shared.width))
        if statusLine.superview !== button {
            button.addSubview(statusLine)
            button.addSubview(resizeGrip)
        }
        let height = button.bounds.height
        let width = statusItem.length
        statusLine.frame = NSRect(x: StatusResizeGrip.width, y: 0,
                                  width: max(0, width - StatusResizeGrip.width * 2), height: height)
        resizeGrip.frame = NSRect(x: 0, y: 0, width: StatusResizeGrip.width, height: height)
        let paused = engine.nowPlaying?.isPlaying == false && !isImporting
        if animated || text != statusLine.text {
            statusLine.show(text, timing: lineTiming, dimmed: paused, animated: animated)
            lastLineState = (paused, statusLine.bounds.width, engine.position(), uptime)
        } else if lineNeedsLayout(paused: paused) {
            statusLine.show(text, timing: lineTiming, dimmed: paused, animated: false)
            lastLineState = (paused, statusLine.bounds.width, engine.position(), uptime)
        }
    }

    private var lastLineState: (paused: Bool, width: CGFloat, position: Int, at: TimeInterval)?
    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Regular polls must not restart a pan that is already in the right place;
    /// a seek within the line, a pause or a new width must.
    private func lineNeedsLayout(paused: Bool) -> Bool {
        guard let last = lastLineState else { return true }
        let expected = last.position + (last.paused ? 0 : Int((uptime - last.at) * 1000))
        return last.paused != paused || last.width != statusLine.bounds.width
            || abs(expected - engine.position()) > 300
    }

    /// Pacing for the current synced line; nil when the text should stay put.
    private var lineTiming: StatusLineTiming? {
        guard !isImporting, Settings.shared.scrollLongLines, !PlayerTheme.reduceMotion,
              let window = engine.currentLineDisplayWindow() else { return nil }
        return StatusLineTiming(elapsed: Double(engine.position() - window.startMs) / 1000,
                                duration: Double(window.endMs - window.startMs) / 1000,
                                isPlaying: engine.nowPlaying?.isPlaying == true)
    }

    /// Without a song the item shrinks to a symbol for the current situation.
    private static func birdGlyph(asleep: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 14), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            LyrebirdArt.drawGlyph(in: context, size: rect.size, asleep: asleep)
            return true
        }
        image.isTemplate = true
        return image
    }

    private func showGlyph(in button: NSStatusBarButton) {
        statusLine.removeFromSuperview()
        resizeGrip.removeFromSuperview()
        lastLineState = nil
        let symbol: String
        switch engine.state {
        case .connecting: symbol = "arrow.triangle.2.circlepath"
        case .stale, .failed: symbol = "exclamationmark.triangle"
        case .suspended: symbol = ""
        case .stopped where currentAccountState.isStorageFailure: symbol = "exclamationmark.triangle"
        case .stopped where currentAccountState == .needsClientID: symbol = "gearshape"
        default: symbol = ""
        }
        button.title = ""
        button.image = symbol.isEmpty ? Self.birdGlyph(asleep: engine.isSuspended)
            : NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        button.imagePosition = .imageOnly
        fitter.stop()
        if statusItem.length != NSStatusItem.squareLength { statusItem.length = NSStatusItem.squareLength }
    }

    // MARK: Item width

    /// The button on screen; its window is wider by the system's padding.
    private var itemFrame: NSRect? {
        guard let button = statusItem.button, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    /// Neighbours come and go, and displays change. Either moves or hides the item.
    private func observeStatusItem() {
        fitter.onChange = { [weak self] in self?.refreshStatusLine() }
        let center = NotificationCenter.default
        let check: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.fitter.check() }
        }
        if let window = statusItem.button?.window {
            for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                         NSWindow.didChangeOcclusionStateNotification] {
                statusItemObservers.append(center.addObserver(
                    forName: name, object: window, queue: .main, using: check))
            }
        }
        statusItemObservers.append(center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil,
            queue: .main, using: check))
    }

    private func resizeItem(pointer: CGFloat, grabOffset: CGFloat, finished: Bool) {
        guard let itemFrame else { return }
        Settings.shared.width = Double(StatusResizeGrip.width(
            pointer: pointer, itemMaxX: itemFrame.maxX, grabOffset: grabOffset, room: fitter.room))
        fitter.isPaused = !finished
        refreshStatusLine()
        if finished { refreshPreferences() }
    }

    // MARK: Click handling

    @objc private func statusClicked() {
        let event = NSApp.currentEvent
        let isMenuClick = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        if isMenuClick {
            showMenu()
        } else {
            togglePlayer()
        }
    }

    private func togglePlayer() {
        guard let button = statusItem.button else { return }
        if panel.isShown {
            panel.close()
        } else {
            _ = player.view
            player.reload()
            panel.show(below: button)
            if engine.isSuspended { engine.nudge() }
        }
    }

    private func showMenu() {
        statusItem.menu = buildMenu()
        statusItem.button?.performClick(nil)
        statusItem.menu = nil   // restore custom click handling
    }

    private static func openSpotify() {
        if let appURL = URL(string: "spotify:") {
            NSWorkspace.shared.open(appURL)
        }
    }

    // MARK: Menu

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.minimumWidth = MenuLayout.width
        let hasClient = Settings.shared.clientId?.isEmpty == false
        let loggedIn = currentAccountState == .ready

        if let np = engine.nowPlaying {
            let header = NSMenuItem(title: fixedMenuTitle("\(np.title) — \(np.artist)"), action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
        }

        menu.addItem(item(panel.isShown ? "Hide Lyrbar" : "Show Lyrbar",
                          #selector(menuShowLyrics), symbol: "text.alignleft"))

        if hasClient && loggedIn {
            if engine.isSuspended {
                menu.addItem(item("Resume Syncing", #selector(menuResume), symbol: "play.fill"))
            }
            if engine.nowPlaying != nil {
                menu.addItem(.separator())
                menu.addItem(section("Playback"))
                menu.addItem(item("Previous Track", #selector(menuPrevious), symbol: "backward.fill"))
                let playTitle = engine.nowPlaying?.isPlaying == true ? "Pause" : "Play"
                let playSymbol = engine.nowPlaying?.isPlaying == true ? "pause.fill" : "play.fill"
                menu.addItem(item(playTitle, #selector(menuPlayPause), symbol: playSymbol))
                menu.addItem(item("Next Track", #selector(menuNextTrack), symbol: "forward.fill"))
                menu.addItem(item("Copy Spotify Song Link", #selector(menuCopySongLink), symbol: "link"))

                let fixItem = NSMenuItem(title: "Fix Lyrics", action: nil, keyEquivalent: "")
                fixItem.image = menuImage("music.note.list")
                let fixMenu = NSMenu()
                if engine.candidates.isEmpty {
                    fixMenu.addItem(informationalItem("No matches available"))
                } else {
                    for (index, candidate) in engine.candidates.enumerated() {
                        let candidateItem = NSMenuItem(
                            title: fixedMenuTitle("Match \(index + 1): \(candidate.label) · \(candidate.source)"),
                            action: #selector(menuSelectCandidate(_:)),
                            keyEquivalent: ""
                        )
                        candidateItem.target = self
                        candidateItem.representedObject = [engine.nowPlaying?.trackId ?? "", candidate.fingerprint]
                        candidateItem.state = index == engine.candidateIndex ? .on : .off
                        fixMenu.addItem(candidateItem)
                    }
                }
                fixMenu.addItem(.separator())
                fixMenu.addItem(item("Mark Current as Wrong", #selector(menuTrash),
                                     enabled: engine.current != nil, symbol: "xmark.circle"))
                fixMenu.addItem(item("Reload Lyrics", #selector(menuReload), symbol: "arrow.clockwise"))
                fixItem.submenu = fixMenu
                menu.addItem(fixItem)
            }
        } else {
            menu.addItem(.separator())
            menu.addItem(section("Setup"))
            if currentAccountState == .authorizing {
                menu.addItem(item("Cancel Spotify Login", #selector(menuCancelLogin),
                                  symbol: "xmark.circle"))
            } else {
                if !hasClient {
                    menu.addItem(item("Set Up Spotify…", #selector(menuSetUp), symbol: "key"))
                } else {
                    menu.addItem(item("Change Spotify Client ID…", #selector(menuSetClientId),
                                      symbol: "key"))
                    let loginTitle = currentAccountState == .needsReauthorization
                        ? "Reconnect Spotify…" : "Log In to Spotify…"
                    let login = item(loginTitle, #selector(menuLogin), symbol: "person.crop.circle")
                    login.isEnabled = currentAccountState == .needsLogin
                        || currentAccountState == .needsReauthorization
                    menu.addItem(login)
                }
            }
        }

        menu.addItem(.separator())
        menu.addItem(item("Settings…", #selector(menuPreferences), symbol: "gearshape"))
        menu.addItem(item("About Lyrbar", #selector(menuAbout), symbol: "info.circle"))
        menu.addItem(item("Quit Lyrbar", #selector(menuQuit), symbol: "power"))
        return menu
    }

    private func section(_ title: String) -> NSMenuItem {
        let mi = NSMenuItem()
        mi.view = MenuSectionHeaderView(title)
        return mi
    }

    private func item(_ title: String, _ action: Selector?, enabled: Bool = true, symbol: String? = nil) -> NSMenuItem {
        let mi = NSMenuItem(title: fixedMenuTitle(title), action: action, keyEquivalent: "")
        mi.target = self
        mi.isEnabled = enabled && action != nil
        if let symbol { mi.image = menuImage(symbol) }
        return mi
    }

    private func informationalItem(_ title: String, symbol: String? = nil) -> NSMenuItem {
        let mi = NSMenuItem(title: fixedMenuTitle(title), action: nil, keyEquivalent: "")
        mi.isEnabled = false
        if let symbol { mi.image = menuImage(symbol) }
        return mi
    }

    private func menuImage(_ symbol: String) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        return NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
    }

    private func fixedMenuTitle(_ title: String) -> String {
        let font = NSFont.menuFont(ofSize: 0)
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        guard (title as NSString).size(withAttributes: attributes).width > MenuLayout.titleWidth else {
            return title
        }

        let ellipsis = "…"
        var low = 0
        var high = title.count
        var best = ellipsis
        while low <= high {
            let mid = (low + high) / 2
            let prefix = String(title.prefix(mid)) + ellipsis
            let width = (prefix as NSString).size(withAttributes: attributes).width
            if width <= MenuLayout.titleWidth {
                best = prefix
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return best
    }

    // MARK: Menu actions

    @objc private func menuShowLyrics() { togglePlayer() }
    private func copyCurrentSongLink() -> Bool {
        guard let trackId = engine.nowPlaying?.trackId else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString("https://open.spotify.com/track/\(trackId)", forType: .string)
    }
    @objc private func menuSelectCandidate(_ sender: NSMenuItem) {
        guard let match = sender.representedObject as? [String], match.count == 2 else { return }
        engine.selectCandidate(fingerprint: match[1], trackID: match[0])
    }
    @objc private func menuTrash() {
        _ = player.view
        player.rejectCurrentMatch()
    }
    @objc private func menuReload() { engine.reload() }
    @objc private func menuResume() { engine.resume() }
    @objc private func menuPrevious() {
        performPlayback(.previous)
    }
    @objc private func menuPlayPause() {
        let playing = engine.nowPlaying?.isPlaying ?? false
        performPlayback(playing ? .pause : .play)
    }
    @objc private func menuNextTrack() {
        performPlayback(.next)
    }
    @objc private func menuCopySongLink() { _ = copyCurrentSongLink() }
    @objc private func menuPreferences() { showPreferences() }
    @objc private func menuBuildLibrary() {
        guard !LibraryBuilder.shared.isRunning else { return }
        guard currentAccountState == .ready else {
            present(AuthError.notLoggedIn, asAlert: true)
            return
        }
        let confirmation = NSAlert()
        confirmation.messageText = "Build your local lyrics library?"
        confirmation.informativeText = "Lyrbar will scan your top tracks, Liked Songs, recent plays, owned playlists, and saved albums. It will fetch at most 300 uncached songs this run; you can pause or cancel from Settings. Song metadata is sent to your selected lyrics provider."
        confirmation.addButton(withTitle: "Build Library")
        confirmation.addButton(withTitle: "Cancel")
        guard confirmation.runModal() == .alertFirstButtonReturn else { return }
        isImporting = true
        latestLibraryProgress = LibraryProgress(done: 0, total: 0,
                                                phase: "Checking Spotify access…",
                                                stage: .preflight)
        preferencesController.updateLibraryProgress(latestLibraryProgress)
        render("📥 Building lyrics library…")
        let kind = Settings.shared.provider
        Task {
            let result = await LibraryBuilder.shared.run(
                client: client, store: LyricsStore.shared, kind: kind
            ) { progress in
                Task { @MainActor in self.showImportProgress(progress) }
            }
            self.finishImport(result)   // back on the main actor here
        }
    }

    private func showImportProgress(_ p: LibraryProgress) {
        guard isImporting else { return }
        latestLibraryProgress = p
        preferencesController.updateLibraryProgress(p)
        render(p.total > 0 ? "📥 \(p.done)/\(p.total) lyrics…" : "📥 \(p.phase)")
    }

    private func toggleLibraryPause() {
        guard var progress = latestLibraryProgress else { return }
        if LibraryBuilder.shared.isPaused {
            LibraryBuilder.shared.resume()
            progress.stage = .fetching
            progress.phase = "Fetching lyrics…"
        } else {
            LibraryBuilder.shared.pause()
            progress.stage = .paused
            progress.phase = "Library update paused."
        }
        latestLibraryProgress = progress
        preferencesController.updateLibraryProgress(progress)
    }

    private func cancelLibraryImport() {
        LibraryBuilder.shared.cancel()
        guard var progress = latestLibraryProgress else { return }
        progress.stage = .cancelling
        progress.phase = "Cancelling after active requests finish…"
        progress.canCancel = false
        progress.canPause = false
        latestLibraryProgress = progress
        preferencesController.updateLibraryProgress(progress)
        render("📥 Cancelling library update…")
    }

    private func finishImport(_ r: LibraryBuilder.Result) {
        isImporting = false
        latestLibraryProgress = nil
        preferencesController.updateLibraryProgress(nil)
        engine.refreshPresentation()
        let alert = NSAlert()
        if r.cancelled {
            alert.messageText = "Library update cancelled"
        } else if r.unsuccessful {
            alert.alertStyle = .warning
            alert.messageText = "Library update incomplete"
        } else {
            alert.messageText = "Lyrics library updated"
        }
        var info = "Cached lyrics for \(r.added) song\(r.added == 1 ? "" : "s") (checked \(r.scanned)).\n"
        info += "Library now holds \(r.totalTracks) cached song\(r.totalTracks == 1 ? "" : "s")."
        if !r.sources.isEmpty { info += "\n\nFrom: \(r.sources)" }
        if let note = r.note { info += "\n\n⚠︎ \(note)" }
        alert.informativeText = info
        // Outside of this task: a modal alert inside it would hold up everything
        // else on the main actor, and nobody may be there to dismiss it.
        RunLoop.main.perform {
            MainActor.assumeIsolated {
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }

    @objc private func menuSetClientId() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Spotify Client ID"
        alert.informativeText = "Paste the Client ID from your Spotify app at developer.spotify.com.\nThe app's Redirect URI must be exactly:\n\(Settings.shared.redirectURI)"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.stringValue = Settings.shared.clientId ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            saveClientID(field.stringValue)
        }
    }

    @objc private func menuLogin() { beginLogin() }
    @objc private func menuSetUp() { if !panel.isShown { togglePlayer() } }
    @objc private func menuAbout() { AppInfo.showAbout() }
    @objc private func menuCancelLogin() { cancelLogin() }

    func beginLogin() {
        guard Settings.shared.clientId?.isEmpty == false else { menuSetUp(); return }
        guard loginTask == nil else { return }
        setAccountState(.authorizing)
        engine.stop()
        render("♪ lyrbar — opening browser…")
        player.reload()
        refreshPreferences()
        loginTask = Task {
            defer { loginTask = nil }
            do {
                try await auth.login()
                refreshAccountState()
                // Shows that it worked, and what happens next.
                if !panel.isShown { togglePlayer() }
            } catch {
                if error is CancellationError
                    || (error as? LoopbackServer.ServerError) == .cancelled {
                    refreshAccountState()
                    return
                }
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "Spotify login failed"
                alert.informativeText = error.localizedDescription
                alert.runModal()
                refreshAccountState()
            }
        }
    }

    private func cancelLogin() {
        invalidateInteractiveActions()
        auth.cancelLogin()
        loginTask?.cancel()
        refreshAccountState()
    }

    @objc private func menuLogout() {
        invalidateInteractiveActions()
        do {
            try auth.logout()
            refreshAccountState()
        } catch {
            present(error, asAlert: true)
            refreshPreferences()
        }
    }

    @discardableResult
    private func deleteAllLocalData() -> Bool {
        guard !LibraryBuilder.shared.isRunning else {
            cancelLibraryImport()
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Finishing library cancellation"
            alert.informativeText = "Wait for the library update to stop, then choose Delete All Local Data again."
            alert.runModal()
            return false
        }
        invalidateInteractiveActions()
        engine.stop()
        var failures: [Error] = []
        do { try auth.logout() } catch { failures.append(error) }
        do { try LyricsStore.shared.clearAllReportingErrors() }
        catch { failures.append(error) }
        UserDefaults.standard.removePersistentDomain(forName: "com.lyrbar.app")
        UserDefaults.lyrbar.removePersistentDomain(forName: UserDefaults.lyrbarDomain)
        AppNetwork.clearLegacySharedState()
        let logURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/lyrbar/lyrbar.log")
        try? FileManager.default.removeItem(at: logURL)
        refreshAccountState()
        if !failures.isEmpty {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Some local data could not be removed"
            alert.informativeText = failures.map(\.localizedDescription)
                .joined(separator: "\n")
            alert.runModal()
            return false
        }
        return true
    }

    @objc private func menuHelp() {
        NSWorkspace.shared.open(AppInfo.spotifyDashboard)
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Create a Spotify app"
        alert.informativeText = """
        1. Open developer.spotify.com/dashboard and click “Create app”.
        2. Set the Redirect URI to exactly:
           \(Settings.shared.redirectURI)
        3. Under APIs, tick “Web API”.
        4. Copy the Client ID and paste it into Settings → Account.
        """
        alert.runModal()
    }

    @objc private func menuQuit() { NSApp.terminate(nil) }
}
