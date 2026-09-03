import AppKit

@MainActor
final class StatusController: NSObject, LyricsEngineDelegate, NSPopoverDelegate {
    private enum PlaybackCommand {
        case previous
        case play
        case pause
        case next
    }

    private final class WeakViewReference {
        weak var value: NSView?

        init(_ value: NSView) {
            self.value = value
        }
    }

    private enum InteractiveAction {
        case playback(PlaybackCommand, trackID: String)
        case seek(milliseconds: Int, trackID: String)
        case deviceList(anchor: WeakViewReference)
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

    private let popover = NSPopover()
    private lazy var popoverVC = LyricsPopoverController(engine: engine)
    private lazy var preferencesController = PreferencesController()

    private let statusClipView = PassthroughClipView()
    private let statusLabel = NSTextField(labelWithString: "")
    /// Off-screen twin of `statusLabel` used purely for width measurement, so
    /// the fit/scroll decision uses the exact metric the cell renders with.
    private let sizingLabel: NSTextField = {
        let l = NSTextField(labelWithString: "")
        l.maximumNumberOfLines = 1
        return l
    }()
    private var statusText = "♪ lyrbar"
    private var clickMonitor: Any?
    private var widthRenderTimer: Timer?
    private var scrollTimer: Timer?
    private var scrollState: ScrollState?
    private var isImporting = false
    private var latestLibraryProgress: LibraryProgress?
    private var resolvedAccountState: LyricsPopoverAccountState = .needsClientID
    private var tokenStoreObserver: NSObjectProtocol?
    private var loginTask: Task<Void, Never>?
    private var accountGeneration: UInt64 = 0
    private var interactiveActionSequence: UInt64 = 0
    private var interactiveActionTasks: [UInt64: Task<Void, Never>] = [:]
    private var lastFailedInteractiveAction: FailedInteractiveAction?
    private let scrollFrameInterval: TimeInterval = 1.0 / 20.0

    private struct ScrollState {
        var text: String
        var font: NSFont
        var visibleWidth: CGFloat
        var textWidth: CGFloat
        var overflowWidth: CGFloat
        var startMs: Int
        var endMs: Int
        var delayMs: Int
        var arriveEarlyMs: Int
    }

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

    private final class PassthroughClipView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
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
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = popoverVC
        popoverVC.onSeek = { [weak self] ms in
            self?.performSeek(to: ms)
        }
        popoverVC.onSelectMatch = { [weak self] index in
            _ = self?.engine.selectCandidate(at: index)
        }
        popoverVC.onTrash = { [weak self] in
            self?.engine.trashCurrent() ?? false
        }
        popoverVC.onUndoWrongLyrics = { [weak self] trackID, fingerprint in
            self?.engine.restoreRejected(trackID: trackID, fingerprint: fingerprint) ?? false
        }
        popoverVC.onReloadLyrics = { [weak self] in self?.engine.reload() }
        popoverVC.onResume = { [weak self] in self?.engine.resume() }
        popoverVC.onPrevious = { [weak self] in
            self?.performPlayback(.previous)
        }
        popoverVC.onNext = { [weak self] in
            self?.performPlayback(.next)
        }
        popoverVC.onPlayPause = { [weak self] in
            guard let self else { return }
            let playing = self.engine.nowPlaying?.isPlaying ?? false
            self.performPlayback(playing ? .pause : .play)
        }
        popoverVC.onShowDevices = { [weak self] anchor in self?.showDeviceMenu(from: anchor) }
        popoverVC.onCopySongLink = { [weak self] in self?.copyCurrentSongLink() ?? false }
        popoverVC.onShowSettings = { [weak self] section in
            self?.showPreferences(section: section)
        }
        popoverVC.onLogin = { [weak self] in self?.beginLogin() }
        popoverVC.onCancelLogin = { [weak self] in self?.cancelLogin() }
        popoverVC.onHelp = { [weak self] in self?.menuHelp() }
        popoverVC.onOpenSpotify = { Self.openSpotify() }
        popoverVC.onRetry = { [weak self] in self?.retryLastInteractiveActionOrPoll() }
        popoverVC.onPreferredContentSizeChange = { [weak self] size in
            guard self?.popover.isShown == true else { return }
            self?.popover.contentSize = size
        }
        configurePreferences()
        refreshAccountState()
    }

    private func configurePreferences() {
        preferencesController.onAppearanceChanged = { [weak self] in
            self?.popoverVC.applyAppearancePreferences()
            self?.scheduleWidthRender()
        }
        preferencesController.onWidthChanged = { [weak self] _ in self?.scheduleWidthRender() }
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
            self?.popoverVC.reload()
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
        if popover.isShown { popoverVC.reload() }
        refreshPreferences()
    }

    private var currentAccountState: LyricsPopoverAccountState {
        resolvedAccountState
    }

    private func setAccountState(_ state: LyricsPopoverAccountState) {
        if state != resolvedAccountState { invalidateInteractiveActions() }
        if state != .ready, LibraryBuilder.shared.isRunning {
            cancelLibraryImport()
        }
        resolvedAccountState = state
        popoverVC.accountState = state
    }

    private func refreshPreferences() {
        guard preferencesController.window?.isVisible == true else { return }
        preferencesController.refresh(accountState: currentAccountState,
                                      currentSongOffset: engine.nowPlaying == nil ? nil : engine.currentOffsetMs,
                                      currentSongTitle: engine.nowPlaying?.title)
        preferencesController.updateLibraryProgress(latestLibraryProgress)
    }

    private func showPreferences(section: PreferencesSection? = nil) {
        closePopover()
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
        popoverVC.reload()
        refreshPreferences()
    }
    func engineDidChangeCurrentLine(_ index: Int?) { popoverVC.highlight(index) }
    func engineDidUpdateUpNext(_ upNext: UpNext?) { popoverVC.updateUpNext(upNext) }
    func engineDidUpdateState(_ state: LyricsEngineState) {
        if synchronizeAccountState(for: state) { return }
        if !state.isProblem { lastFailedInteractiveAction = nil }
        if popover.isShown { popoverVC.reload() }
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

        let accountState: LyricsPopoverAccountState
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
        if popover.isShown { popoverVC.reload() }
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

    /// Runs user-initiated Spotify actions with a UI/account generation token.
    /// Only the latest action may publish a result, and no action that started
    /// before logout, login, or a Client ID change can mutate the stopped UI.
    private func executeInteractiveAction(_ action: InteractiveAction) {
        guard currentAccountState == .ready else { return }
        interactiveActionSequence &+= 1
        let sequence = interactiveActionSequence
        let generation = accountGeneration
        lastFailedInteractiveAction = nil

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
                    guard self.canPublishInteractiveResult(sequence: sequence,
                                                           generation: generation) else { return }
                    self.lastFailedInteractiveAction = nil
                    self.engine.nudge()

                case .seek(let milliseconds, _):
                    try await self.client.seek(toMs: milliseconds)
                    guard self.canPublishInteractiveResult(sequence: sequence,
                                                           generation: generation) else { return }
                    self.lastFailedInteractiveAction = nil
                    self.engine.nudge()

                case .deviceList(let anchor):
                    let devices = try await self.client.devicesReportingErrors()
                    guard self.canPublishInteractiveResult(sequence: sequence,
                                                           generation: generation),
                          let view = self.visibleDeviceAnchor(anchor) else { return }
                    self.lastFailedInteractiveAction = nil
                    self.presentDeviceMenu(devices, from: view)

                case .deviceTransfer(let id):
                    try await self.client.transferPlaybackReportingErrors(to: id)
                    try await Task.sleep(nanoseconds: 400_000_000)
                    guard self.canPublishInteractiveResult(sequence: sequence,
                                                           generation: generation) else { return }
                    self.lastFailedInteractiveAction = nil
                    self.engine.nudge()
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
                self.present(error)
                if case .deviceList(let anchor) = action,
                   let view = self.visibleDeviceAnchor(anchor),
                   self.accountGeneration == generation {
                    self.presentDeviceErrorMenu(issue, from: view)
                }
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
            engine.nudge()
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
        case .deviceList(let anchor):
            return visibleDeviceAnchor(anchor) != nil
        case .deviceTransfer:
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

    private func visibleDeviceAnchor(_ anchor: WeakViewReference) -> NSView? {
        guard popover.isShown,
              let view = anchor.value,
              let window = view.window,
              window.isVisible else { return nil }
        return view
    }

    private func present(_ error: Error, asAlert: Bool = false) {
        guard !(error is CancellationError) else { return }
        let issue = UserFacingIssue.from(error)
        engine.report(error)
        if popover.isShown { popoverVC.reload() }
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

    // MARK: Device picker

    /// Fetch Spotify Connect devices and show a picker anchored to `anchor`.
    private func showDeviceMenu(from anchor: NSView) {
        executeInteractiveAction(.deviceList(anchor: WeakViewReference(anchor)))
    }

    private func presentDeviceMenu(_ devices: [SpotifyClient.Device], from anchor: NSView) {
        let menu = NSMenu()
        menu.minimumWidth = MenuLayout.width
        if devices.isEmpty {
            let mi = NSMenuItem(title: "No devices available", action: nil, keyEquivalent: "")
            mi.isEnabled = false
            menu.addItem(mi)
            menu.addItem(.separator())
            let hint = NSMenuItem(title: fixedMenuTitle("Open Spotify on a device to see it here"),
                                  action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        } else {
            let header = NSMenuItem(title: "Play on…", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for device in devices {
                let item = NSMenuItem(title: fixedMenuTitle(device.name),
                                      action: #selector(devicePicked(_:)),
                                      keyEquivalent: "")
                item.target = self
                item.representedObject = device.id
                item.state = device.isActive ? .on : .off
                let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
                item.image = NSImage(systemSymbolName: device.symbolName,
                                     accessibilityDescription: nil)?
                    .withSymbolConfiguration(config)
                menu.addItem(item)
            }
        }
        guard popover.isShown, anchor.window?.isVisible == true else { return }
        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: anchor.bounds.height + 4),
                   in: anchor)
    }

    private func presentDeviceErrorMenu(_ issue: UserFacingIssue, from anchor: NSView) {
        let menu = NSMenu()
        menu.minimumWidth = MenuLayout.width
        let item = NSMenuItem(title: fixedMenuTitle(issue.title), action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
        guard popover.isShown, anchor.window?.isVisible == true else { return }
        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: anchor.bounds.height + 4),
                   in: anchor)
    }

    @objc private func devicePicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        executeInteractiveAction(.deviceTransfer(id: id))
    }

    // MARK: Rendering

    private func render(_ text: String) {
        statusText = text
        guard let button = statusItem.button else { return }
        let font = NSFont.systemFont(ofSize: 13)
        button.font = font
        button.imagePosition = .noImage
        button.setAccessibilityLabel("Lyrbar")
        button.setAccessibilityValue(text)
        button.setAccessibilityHelp("Open Lyrbar. Control-click for the menu.")

        // Keep idle states compact, but make setup, connection, and error states
        // visually distinct rather than making every condition look like idle.
        if engine.nowPlaying == nil {
            stopScrolling()
            removeStatusLabel()
            button.alignment = .center
            switch engine.state {
            case .connecting:
                button.title = "↻"
            case .stale, .failed:
                button.title = "⚠︎"
            case .suspended:
                button.title = "⏸"
            case .stopped where currentAccountState.isStorageFailure:
                button.title = "⚠︎"
            case .stopped where currentAccountState == .needsClientID:
                button.title = "⚙︎"
            default:
                button.title = "♪"
            }
            button.toolTip = text
            if statusItem.length != NSStatusItem.variableLength {
                statusItem.length = NSStatusItem.variableLength
            }
            return
        }

        // Draw through our own clipped label so overflow never bleeds into
        // neighbouring menu bar items.
        button.alignment = .center
        // Fixed width set by the slider; only mutate when it actually changes
        // to avoid menu-bar layout thrash.
        let width = Settings.shared.width
        if statusItem.length != width { statusItem.length = width }
        let visibleWidth = CGFloat(width - 14)
        installStatusLabel(in: button, visibleWidth: visibleWidth, font: font)
        let textWidth = measuredWidth(text, font: font)
        if shouldScroll(text, visibleWidth: visibleWidth, font: font, measuredWidth: textWidth) {
            startScrolling(text, visibleWidth: visibleWidth, font: font)
        } else {
            stopScrolling()
            let fits = textWidth <= visibleWidth
            setStatusLabel(text,
                           visibleWidth: visibleWidth,
                           labelWidth: visibleWidth,
                           x: 0,
                           font: font,
                           alignment: fits ? .center : .left)
        }
        button.toolTip = text
    }

    private func installStatusLabel(in button: NSStatusBarButton, visibleWidth: CGFloat, font: NSFont) {
        button.title = ""
        button.image = nil

        if statusClipView.superview !== button {
            statusClipView.removeFromSuperview()
            statusClipView.wantsLayer = true
            statusClipView.layer?.masksToBounds = true
            button.addSubview(statusClipView)

            statusLabel.isBordered = false
            statusLabel.isEditable = false
            statusLabel.isSelectable = false
            statusLabel.drawsBackground = false
            statusLabel.maximumNumberOfLines = 1
            statusLabel.textColor = .labelColor
            statusClipView.addSubview(statusLabel)
        }

        let height = max(button.bounds.height, 22)
        statusClipView.frame = NSRect(x: 7, y: 0, width: visibleWidth, height: height)
        statusLabel.font = font
    }

    private func removeStatusLabel() {
        statusClipView.removeFromSuperview()
    }

    private func setStatusLabel(_ text: String,
                                visibleWidth: CGFloat,
                                labelWidth: CGFloat,
                                x: CGFloat,
                                font: NSFont,
                                alignment: NSTextAlignment) {
        let height = max(statusClipView.bounds.height, 22)
        statusLabel.font = font
        statusLabel.stringValue = text
        statusLabel.alignment = alignment
        statusLabel.lineBreakMode = labelWidth <= visibleWidth ? .byTruncatingTail : .byClipping
        statusLabel.cell?.lineBreakMode = statusLabel.lineBreakMode

        let labelHeight = ceil(statusLabel.intrinsicContentSize.height)
        statusLabel.frame = NSRect(
            x: x,
            y: floor((height - labelHeight) / 2),
            width: max(visibleWidth, labelWidth),
            height: labelHeight
        )
    }

    private func shouldScroll(_ text: String, visibleWidth: CGFloat, font: NSFont, measuredWidth: CGFloat) -> Bool {
        guard Settings.shared.scrollLongLines else { return false }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return false }
        guard
            let idx = engine.currentLineIndex,
            engine.lines.indices.contains(idx),
            text == (engine.lines[idx].text.isEmpty ? "♪" : engine.lines[idx].text),
            measuredWidth > visibleWidth
        else { return false }
        return engine.currentLineDisplayWindow() != nil
    }

    private func startScrolling(_ text: String, visibleWidth: CGFloat, font: NSFont) {
        guard statusItem.button != nil, let window = engine.currentLineDisplayWindow() else { return }
        let textWidth = measuredWidth(text, font: font)
        let lineDurationMs = max(1, window.endMs - window.startMs)
        let delayMs = min(750, max(200, Int(Double(lineDurationMs) * 0.18)))
        let arriveEarlyMs = min(450, max(150, Int(Double(lineDurationMs) * 0.12)))
        let trailingPad: CGFloat = 12

        scrollState = ScrollState(
            text: text,
            font: font,
            visibleWidth: visibleWidth,
            textWidth: textWidth + trailingPad,
            overflowWidth: textWidth - visibleWidth + trailingPad,
            startMs: window.startMs,
            endMs: window.endMs,
            delayMs: delayMs,
            arriveEarlyMs: arriveEarlyMs
        )
        setStatusLabel(text,
                       visibleWidth: visibleWidth,
                       labelWidth: textWidth + trailingPad,
                       x: 0,
                       font: font,
                       alignment: .left)
        scrollTimer?.invalidate()
        scrollTimer = Timer.scheduledTimer(withTimeInterval: scrollFrameInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.renderScrollFrame() }
        }
    }

    private func stopScrolling() {
        scrollTimer?.invalidate()
        scrollTimer = nil
        scrollState = nil
    }

    private func renderScrollFrame() {
        guard let state = scrollState else { return }
        let pos = engine.position()
        let scrollStartMs = state.startMs + state.delayMs
        let scrollEndMs = max(scrollStartMs + 1, state.endMs - state.arriveEarlyMs)
        let progress: Double
        if pos <= scrollStartMs {
            progress = 0
        } else {
            progress = min(1, Double(pos - scrollStartMs) / Double(scrollEndMs - scrollStartMs))
        }
        let offset = state.overflowWidth * CGFloat(progress)
        var frame = statusLabel.frame
        frame.origin.x = -offset
        statusLabel.frame = frame
        if progress >= 1 {
            scrollTimer?.invalidate()
            scrollTimer = nil
        }
    }

    private func scheduleWidthRender() {
        widthRenderTimer?.invalidate()
        widthRenderTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.widthRenderTimer = nil
                self.render(self.statusText)
            }
        }
    }

    /// Width the text needs to render *without* truncating, measured through an
    /// NSTextField cell so it matches `statusLabel` exactly. `NSString.size` runs
    /// a few points short of the cell's layout, which made lines that overflow by
    /// only a char or two read as "fitting" — so they truncated with an ellipsis
    /// instead of scrolling. Using the cell's own metric closes that gap.
    private func measuredWidth(_ s: String, font: NSFont) -> CGFloat {
        sizingLabel.font = font
        sizingLabel.stringValue = s
        return ceil(sizingLabel.intrinsicContentSize.width)
    }

    // MARK: Click handling

    @objc private func statusClicked() {
        let event = NSApp.currentEvent
        let isMenuClick = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        if isMenuClick {
            showMenu()
        } else {
            togglePopover()
        }
    }

    private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            closePopover()
        } else {
            _ = popoverVC.view
            popoverVC.reload()
            popover.contentSize = popoverVC.preferredContentSize
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
            popover.contentSize = popoverVC.preferredContentSize
            popoverVC.highlight(engine.currentLineIndex)
            NSApp.activate(ignoringOtherApps: true)
            installClickMonitor()
        }
    }

    private func closePopover() {
        popover.performClose(nil)
        removeClickMonitor()
    }

    private func installClickMonitor() {
        removeClickMonitor()
        // Clicks in *other* apps (incl. the desktop / another menu bar item)
        // don't always reach a transient popover from an accessory app.
        clickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.closePopover()
        }
    }

    private func removeClickMonitor() {
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
    }

    func popoverDidClose(_ notification: Notification) { removeClickMonitor() }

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

        menu.addItem(item(popover.isShown ? "Hide Lyrbar" : "Show Lyrbar",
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
                        candidateItem.representedObject = index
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
                menu.addItem(item(hasClient ? "Set Spotify Client ID…" : "① Set Spotify Client ID…",
                                  #selector(menuSetClientId),
                                  symbol: "key"))
                let loginTitle = currentAccountState == .needsReauthorization
                    ? "Reconnect Spotify…" : "② Log in to Spotify…"
                let login = item(loginTitle, #selector(menuLogin), symbol: "person.crop.circle")
                login.isEnabled = hasClient && (currentAccountState == .needsLogin
                    || currentAccountState == .needsReauthorization)
                menu.addItem(login)
            }
            menu.addItem(.separator())
            menu.addItem(item("How to get a Client ID…", #selector(menuHelp), symbol: "questionmark.circle"))
        }

        menu.addItem(.separator())
        menu.addItem(item("Settings…", #selector(menuPreferences), symbol: "gearshape"))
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

    private func viewItem(_ view: NSView) -> NSMenuItem {
        let mi = NSMenuItem()
        mi.view = view
        return mi
    }

    // MARK: Menu actions

    @objc private func menuShowLyrics() { togglePopover() }
    private func copyCurrentSongLink() -> Bool {
        guard let trackId = engine.nowPlaying?.trackId else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString("https://open.spotify.com/track/\(trackId)", forType: .string)
    }
    @objc private func menuNextMatch() { engine.cycleCandidate() }
    @objc private func menuSelectCandidate(_ sender: NSMenuItem) {
        guard let index = sender.representedObject as? Int,
              engine.candidates.indices.contains(index) else { return }
        _ = engine.selectCandidate(at: index)
    }
    @objc private func menuTrash() {
        _ = popoverVC.view
        popoverVC.rejectCurrentMatchFromExternalAction()
    }
    @objc private func menuReload() { engine.reload() }
    @objc private func menuResetOffset() { engine.setOffset(0) }
    @objc private func menuResetGlobalOffset() { engine.setGlobalOffset(0) }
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
    @objc private func menuToggleLongLineScroll() {
        Settings.shared.scrollLongLines.toggle()
        scheduleWidthRender()
    }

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
        NSApp.activate(ignoringOtherApps: true)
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
        alert.runModal()
        engine.refreshPresentation()
    }

    @objc private func menuSetProvider(_ sender: NSMenuItem) {
        guard !LibraryBuilder.shared.isRunning else { return }
        guard let raw = sender.representedObject as? String,
              let kind = LyricsProviderKind(rawValue: raw) else { return }
        Settings.shared.provider = kind
        engine.reload()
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
    @objc private func menuCancelLogin() { cancelLogin() }

    func beginLogin() {
        guard Settings.shared.clientId?.isEmpty == false else { menuSetClientId(); return }
        guard loginTask == nil else { return }
        setAccountState(.authorizing)
        engine.stop()
        render("♪ lyrbar — opening browser…")
        popoverVC.reload()
        refreshPreferences()
        loginTask = Task {
            defer { loginTask = nil }
            do {
                try await auth.login()
                refreshAccountState()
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
        UserDefaults(suiteName: "com.lyrbar.app")?.removePersistentDomain(forName: "com.lyrbar.app")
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
        NSWorkspace.shared.open(URL(string: "https://developer.spotify.com/dashboard")!)
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Create a Spotify app"
        alert.informativeText = """
        1. Open developer.spotify.com/dashboard and click “Create app”.
        2. Set the Redirect URI to exactly:
           \(Settings.shared.redirectURI)
        3. Under APIs, tick “Web API”.
        4. Copy the Client ID, then use “Set Spotify Client ID…”.
        """
        alert.runModal()
    }

    @objc private func menuQuit() { NSApp.terminate(nil) }
}
