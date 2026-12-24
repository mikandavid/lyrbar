import AppKit

enum PreferencesSection: Int, CaseIterable {
    case general
    case appearance
    case lyrics
    case libraryPrivacy
    case account
}

/// Makes a scrolling page start at its top instead of its bottom.
private final class TopAlignedView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class PreferencesController: NSWindowController, NSWindowDelegate {
    var onAppearanceChanged: (() -> Void)?
    var onWidthChanged: ((Double) -> Void)?
    var onProviderChanged: ((LyricsProviderKind) -> Void)?
    var onGlobalOffsetChanged: ((Int) -> Void)?
    var onSongOffsetChanged: ((Int) -> Void)?
    var onAutoSyncChanged: (() -> Void)?
    var autoSyncStatus = "" {
        didSet {
            autoSyncLabel.stringValue = autoSyncStatus
            autoSyncLabel.isHidden = autoSyncStatus.isEmpty
        }
    }
    var onBuildLibrary: (() -> Void)?
    var onPauseLibrary: (() -> Void)?
    var onCancelLibrary: (() -> Void)?
    var onClearLibrary: (() -> Void)?
    var onRejectedMatchesChanged: (() -> Void)?
    var onDeleteAllData: (() -> Bool)?
    var onSaveClientID: ((String) -> Void)?
    var onLogin: (() -> Void)?
    var onLogout: (() -> Void)?
    var onCancelLogin: (() -> Void)?
    var onRetryAccountStorage: (() -> Void)?
    var onHelp: (() -> Void)?

    private let tabs = NSTabViewController()

    private let widthPreset = NSSegmentedControl(labels: MenuBarWidthPreset.allCases.map(\.title),
                                                  trackingMode: .selectOne,
                                                  target: nil,
                                                  action: nil)
    private lazy var widthSlider = SliderItemView(title: "Exact menu bar width",
                                                  range: Settings.widthRange,
                                                  value: Settings.shared.width,
                                                  width: 500,
                                                  format: { "\(Int($0)) points" })
    private let scrollLongLines = NSButton(checkboxWithTitle: "Scroll long menu bar lyrics",
                                           target: nil,
                                           action: nil)
    private lazy var fontSlider = SliderItemView(title: "Lyric text size",
                                                 range: UISettings.lyricFontRange,
                                                 value: UISettings.shared.lyricFontSize,
                                                 width: 500,
                                                 format: { "\(Int($0)) points" })
    private let alignmentPopup = NSPopUpButton()
    private let followLyrics = NSButton(checkboxWithTitle: "Follow the current lyric automatically",
                                        target: nil,
                                        action: nil)

    private let launchAtLogin = NSButton(checkboxWithTitle: "Open Lyrbar at login",
                                         target: nil, action: nil)
    private let providerPopup = NSPopUpButton()
    private let autoSync = NSButton(checkboxWithTitle: "Correct timing by listening to the song (experimental)",
                                    target: nil, action: nil)
    private lazy var autoSyncLabel = info("")
    private lazy var lyricLead = SliderItemView(title: "Show lines early",
                                                range: Settings.leadRange,
                                                value: Double(Settings.shared.lyricLeadMs),
                                                width: 500,
                                                format: { String(format: "%.1f s before they are sung", $0 / 1000) })
    private lazy var globalOffset = SliderItemView(title: "Global lyric timing",
                                                   range: Settings.offsetRange,
                                                   value: Double(Settings.shared.globalOffsetMs),
                                                   width: 500,
                                                   format: SliderItemView.lyricOffsetDescription)
    private lazy var songOffset = SliderItemView(title: "Current song timing",
                                                 range: Settings.offsetRange,
                                                 value: 0,
                                                 width: 500,
                                                 format: SliderItemView.lyricOffsetDescription)

    private let libraryCount = NSTextField(labelWithString: "")
    private let libraryProgress = NSTextField(labelWithString: "")
    private let buildLibraryButton = NSButton(title: "Build Lyrics Library…", target: nil, action: nil)
    private let pauseLibraryButton = NSButton(title: "Pause", target: nil, action: nil)
    private let cancelLibraryButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let clearLibraryButton = NSButton(title: "Clear Lyrics & Match History…", target: nil, action: nil)
    private let restoreMatchesButton = NSButton(title: "Restore Excluded Matches…", target: nil, action: nil)
    private let deleteAllDataButton = NSButton(title: "Delete All Local Data…", target: nil, action: nil)

    private let accountStatus = NSTextField(labelWithString: "")
    private let accountDetail = NSTextField(wrappingLabelWithString: "")
    private let clientIDField = NSTextField()
    private let saveClientIDButton = NSButton(title: "Save Client ID", target: nil, action: nil)
    private let loginButton = NSButton(title: "Log In to Spotify…", target: nil, action: nil)
    private let logoutButton = NSButton(title: "Log Out", target: nil, action: nil)
    private let retryAccountButton = NSButton(title: "Retry Credential Access", target: nil, action: nil)
    private let openKeychainButton = NSButton(title: "Open Keychain Access…", target: nil, action: nil)
    private var loggedIn = false
    private var isAuthorizing = false
    private var canRemoveCredentials = false
    private var currentAccountState: PlayerAccountState = .needsClientID
    private var latestLibraryProgress: LibraryProgress?
    private var announcedLibraryStage: LibraryPhase?

    init() {
        super.init(window: nil)
        configureTabs()
        let window = NSWindow(contentViewController: tabs)
        window.title = "Lyrbar Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 500))
        window.minSize = NSSize(width: 560, height: 440)
        window.isReleasedWhenClosed = false
        window.center()
        window.delegate = self
        self.window = window
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(section: PreferencesSection? = nil,
              accountState: PlayerAccountState,
              currentSongOffset: Int?,
              currentSongTitle: String?) {
        refresh(accountState: accountState,
                currentSongOffset: currentSongOffset,
                currentSongTitle: currentSongTitle)
        if let section { tabs.selectedTabViewItemIndex = section.rawValue }
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func refresh(accountState: PlayerAccountState,
                 currentSongOffset: Int?,
                 currentSongTitle: String?) {
        currentAccountState = accountState
        loggedIn = accountState == .ready
        isAuthorizing = accountState == .authorizing
        canRemoveCredentials = loggedIn || isAuthorizing
            || accountState == .needsReauthorization
            || accountState.isStorageFailure
        accountStatus.stringValue = {
            switch accountState {
            case .needsClientID: return "Setup required · add a Spotify Client ID"
            case .needsLogin: return "Client ID saved · Spotify is not connected"
            case .needsReauthorization: return "Reconnect required · Spotify authorization needs attention"
            case .authorizing: return "Waiting for authorization in your browser"
            case .storageFailure(let issue): return issue.title
            case .ready: return "Connected to Spotify"
            }
        }()
        accountStatus.textColor = accountState.isStorageFailure
            ? .systemRed : (loggedIn ? .systemGreen : .secondaryLabelColor)
        if case .storageFailure(let issue) = accountState {
            accountDetail.stringValue = issue.message
            accountDetail.isHidden = false
            retryAccountButton.isHidden = false
            openKeychainButton.isHidden = false
        } else if accountState == .needsReauthorization {
            accountDetail.stringValue = "This version adds profile access only to verify playlist ownership during library builds. Approve it once to continue."
            accountDetail.isHidden = false
            retryAccountButton.isHidden = true
            openKeychainButton.isHidden = true
        } else {
            accountDetail.stringValue = ""
            accountDetail.isHidden = true
            retryAccountButton.isHidden = true
            openKeychainButton.isHidden = true
        }
        clientIDField.stringValue = Settings.shared.clientId ?? ""
        clientIDField.isEnabled = !isAuthorizing
        saveClientIDButton.isEnabled = !isAuthorizing
        loginButton.isEnabled = accountState == .needsLogin
            || accountState == .needsReauthorization
        logoutButton.title = isAuthorizing ? "Cancel Login"
            : (accountState.isStorageFailure ? "Remove Credentials" : "Log Out")
        logoutButton.isEnabled = canRemoveCredentials

        launchAtLogin.state = AppInfo.isPackaged && LaunchAtLogin.isEnabled ? .on : .off
        widthSlider.setValue(Settings.shared.width)
        widthPreset.selectedSegment = MenuBarWidthPreset.matching(Settings.shared.width)
            .flatMap { MenuBarWidthPreset.allCases.firstIndex(of: $0) } ?? -1
        scrollLongLines.state = Settings.shared.scrollLongLines ? .on : .off
        fontSlider.setValue(UISettings.shared.lyricFontSize)
        alignmentPopup.selectItem(at: LyricTextAlignment.allCases.firstIndex(of: UISettings.shared.lyricAlignment) ?? 0)
        followLyrics.state = UISettings.shared.followLyrics ? .on : .off
        providerPopup.selectItem(at: LyricsProviderKind.allCases.firstIndex(of: Settings.shared.provider) ?? 0)
        autoSync.state = Settings.shared.autoSync ? .on : .off
        lyricLead.setValue(Double(Settings.shared.lyricLeadMs))
        globalOffset.setValue(Double(Settings.shared.globalOffsetMs))
        songOffset.setValue(Double(currentSongOffset ?? 0))
        songOffset.isEnabled = currentSongOffset != nil
        songOffset.setAccessibilityLabel(currentSongTitle.map { "Lyric timing for \($0)" } ?? "Current song timing")
        refreshLibraryCount()
        updateLibraryProgress(latestLibraryProgress)
    }

    func updateLibraryProgress(_ progress: LibraryProgress?) {
        let previousStage = announcedLibraryStage
        latestLibraryProgress = progress
        let active = progress.map {
            $0.stage != .complete && $0.stage != .cancelled
        } ?? false
        buildLibraryButton.isEnabled = loggedIn && !active
        restoreMatchesButton.isEnabled = !active
        clearLibraryButton.isEnabled = !active
        deleteAllDataButton.isEnabled = !active
        providerPopup.isEnabled = !active
        clientIDField.isEnabled = !isAuthorizing && !active
        saveClientIDButton.isEnabled = !isAuthorizing && !active
        loginButton.isEnabled = !active && (currentAccountState == .needsLogin
            || currentAccountState == .needsReauthorization)
        logoutButton.isEnabled = !active && canRemoveCredentials
        pauseLibraryButton.isHidden = !active || progress?.canPause != true
        cancelLibraryButton.isHidden = !active || progress?.canCancel != true
        pauseLibraryButton.title = progress?.stage == .paused ? "Resume" : "Pause"
        pauseLibraryButton.setAccessibilityLabel(
            progress?.stage == .paused
                ? "Resume lyrics library update"
                : "Pause lyrics library update"
        )

        if let progress, active {
            let counts = progress.total > 0
                ? " · \(progress.done)/\(progress.total)"
                : ""
            libraryProgress.stringValue = progress.phase + counts
            libraryProgress.setAccessibilityValue(libraryProgress.stringValue)
            libraryProgress.isHidden = false
            if progress.stage != previousStage {
                NSAccessibility.post(element: libraryProgress, notification: .valueChanged)
            }
        } else {
            libraryProgress.stringValue = ""
            libraryProgress.isHidden = true
            refreshLibraryCount()
        }
        announcedLibraryStage = progress?.stage
    }

    private func configureTabs() {
        tabs.tabStyle = .toolbar
        addTab(title: "General",
               symbol: "gear",
               introduction: "Core behavior and startup options.",
               controls: generalControls())
        addTab(title: "Appearance",
               symbol: "textformat",
               introduction: "Tune the glanceable menu bar and full-lyrics view.",
               controls: appearanceControls())
        addTab(title: "Lyrics",
               symbol: "music.mic",
               introduction: "Choose sources and correct lyric timing.",
               controls: lyricsControls())
        addTab(title: "Library & Privacy",
               symbol: "externaldrive",
               introduction: "Understand and control what Lyrbar stores and sends.",
               controls: libraryControls())
        addTab(title: "Account",
               symbol: "person.crop.circle",
               introduction: "Connect your own Spotify developer application.",
               controls: accountControls())
    }

    private func generalControls() -> [NSView] {
        let openBehavior = info("Left-click always opens Lyrbar. Control-click or right-click opens the quick menu.")
        launchAtLogin.target = self
        launchAtLogin.action = #selector(launchAtLoginChanged)
        launchAtLogin.isEnabled = AppInfo.isPackaged
        let launchNote = info(AppInfo.isPackaged
            ? "You can also change this in System Settings → General → Login Items."
            : "Available in the packaged app, not when Lyrbar runs from source.")
        let updates = NSButton(title: "Check for Updates…", target: self, action: #selector(updatesTapped))
        let report = NSButton(title: "Report a Problem…", target: self, action: #selector(reportTapped))
        let about = NSStackView(views: [updates, report])
        about.spacing = 8
        let keyboard = info("All player controls support Full Keyboard Access. Lyric rows and the playback position are also exposed to VoiceOver.")
        return [sectionLabel("Interaction"), openBehavior,
                sectionLabel("Startup"), launchAtLogin, launchNote,
                sectionLabel("Accessibility"), keyboard,
                sectionLabel("About"), info("Lyrbar \(AppInfo.version)"), about]
    }

    private func appearanceControls() -> [NSView] {
        widthPreset.target = self
        widthPreset.action = #selector(widthPresetChanged)
        widthPreset.setAccessibilityLabel("Menu bar width preset")
        widthSlider.onPreview = { [weak self] value in
            Settings.shared.width = value
            self?.onWidthChanged?(value)
        }
        widthSlider.onChange = { [weak self] value in
            Settings.shared.width = value
            self?.widthPreset.selectedSegment = -1
            self?.onWidthChanged?(value)
        }
        scrollLongLines.target = self
        scrollLongLines.action = #selector(scrollPreferenceChanged)
        fontSlider.onChange = { [weak self] value in
            UISettings.shared.lyricFontSize = value
            self?.onAppearanceChanged?()
        }

        alignmentPopup.removeAllItems()
        alignmentPopup.addItems(withTitles: LyricTextAlignment.allCases.map(\.title))
        alignmentPopup.target = self
        alignmentPopup.action = #selector(alignmentChanged)
        alignmentPopup.setAccessibilityLabel("Lyric text alignment")
        let alignmentRow = labelledRow("Lyric alignment", control: alignmentPopup)

        followLyrics.target = self
        followLyrics.action = #selector(followPreferenceChanged)
        let systemNote = info("Motion and light or dark appearance follow macOS. The player takes its color from the album cover.")

        let widthNote = info("You can also drag the left edge of the menu bar item. Lyrbar never grows past the free space beside the notch.")
        return [sectionLabel("Menu Bar"), widthPreset, widthSlider, widthNote, scrollLongLines,
                sectionLabel("Full Lyrics"), fontSlider, alignmentRow, followLyrics, systemNote]
    }

    private func lyricsControls() -> [NSView] {
        providerPopup.removeAllItems()
        providerPopup.addItems(withTitles: LyricsProviderKind.allCases.map(\.display))
        providerPopup.target = self
        providerPopup.action = #selector(providerChanged)
        providerPopup.setAccessibilityLabel("Lyrics provider")

        autoSync.target = self
        autoSync.action = #selector(autoSyncChanged)
        autoSync.isEnabled = SongListener.isSupported
        autoSyncLabel.isHidden = autoSyncStatus.isEmpty
        lyricLead.onChange = { value in
            Settings.shared.lyricLeadMs = Int((value / 100).rounded()) * 100
        }
        globalOffset.onChange = { [weak self] value in self?.onGlobalOffsetChanged?(Int(value)) }
        songOffset.onChange = { [weak self] value in self?.onSongOffsetChanged?(Int(value)) }

        let minus = NSButton(title: "−100 ms", target: self, action: #selector(nudgeGlobalEarlier))
        let reset = NSButton(title: "Reset Global", target: self, action: #selector(resetGlobalOffset))
        let plus = NSButton(title: "+100 ms", target: self, action: #selector(nudgeGlobalLater))
        let nudge = NSStackView(views: [minus, reset, plus])
        nudge.orientation = .horizontal
        nudge.spacing = 8
        let timingHelp = info("Positive values show lyrics earlier; negative values show them later. Dragging previews the value and saves once you release.")
        let matchingHelp = info("Use Fix Lyrics in the player’s … menu to compare candidate labels, providers, and previews. Excluding a wrong match is undoable.")

        return [sectionLabel("Source"), labelledRow("Provider", control: providerPopup),
                info("Auto checks available providers. Track metadata is sent only to the selected lyrics services."),
                sectionLabel("Timing"), lyricLead,
                info("Gives you a moment to read a line before it is sung. If lyrics are off for a song, correct that below instead."),
                globalOffset, songOffset, nudge, timingHelp,
                sectionLabel("Auto-Sync"), autoSync, autoSyncLabel,
                info(SongListener.isSupported
                     ? "Lyrbar compares the words it hears with the lyrics and corrects them when they are clearly off. It listens to Spotify, or to all sound of the browser that plays, but not while that browser uses the microphone. Everything stays on this Mac and nothing is recorded to disk. macOS asks for permission and shows an indicator while Lyrbar listens."
                     : "Needs macOS 26."),
                sectionLabel("Matching"), matchingHelp]
    }

    private func libraryControls() -> [NSView] {
        libraryCount.font = .systemFont(ofSize: 13, weight: .semibold)
        buildLibraryButton.target = self
        buildLibraryButton.action = #selector(buildLibraryTapped)
        pauseLibraryButton.target = self
        pauseLibraryButton.action = #selector(pauseLibraryTapped)
        pauseLibraryButton.isHidden = true
        cancelLibraryButton.target = self
        cancelLibraryButton.action = #selector(cancelLibraryTapped)
        cancelLibraryButton.setAccessibilityLabel("Cancel lyrics library update")
        cancelLibraryButton.isHidden = true
        clearLibraryButton.target = self
        clearLibraryButton.action = #selector(clearLibraryTapped)
        restoreMatchesButton.target = self
        restoreMatchesButton.action = #selector(restoreMatchesTapped)
        deleteAllDataButton.target = self
        deleteAllDataButton.action = #selector(deleteAllDataTapped)
        deleteAllDataButton.contentTintColor = .systemRed

        let storage = info("Lyrics, match choices, rejections, and song timing corrections are stored locally so playback can feel immediate.")
        let providerPrivacy = info("When resolving lyrics, Lyrbar sends song metadata according to your provider setting: title, artist, album, and duration to LRCLIB; title and artist to NetEase. It does not send audio or your lyric-reading activity.")
        let buttons = NSStackView(views: [buildLibraryButton, restoreMatchesButton, clearLibraryButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        let importControls = NSStackView(views: [pauseLibraryButton, cancelLibraryButton])
        importControls.orientation = .horizontal
        importControls.spacing = 8
        libraryProgress.font = .systemFont(ofSize: 12, weight: .medium)
        libraryProgress.textColor = .secondaryLabelColor
        libraryProgress.setAccessibilityLabel("Lyrics library update progress")
        libraryProgress.isHidden = true
        return [sectionLabel("Local Library"), libraryCount, storage, buttons,
                libraryProgress, importControls,
                sectionLabel("Provider Privacy"), providerPrivacy,
                sectionLabel("Delete Data"),
                info("Delete All Local Data also disconnects Spotify and removes your saved Client ID and preferences."),
                deleteAllDataButton]
    }

    private func accountControls() -> [NSView] {
        accountStatus.font = .systemFont(ofSize: 13, weight: .semibold)
        accountDetail.font = .systemFont(ofSize: 12)
        accountDetail.textColor = .secondaryLabelColor
        accountDetail.maximumNumberOfLines = 0
        clientIDField.placeholderString = "Spotify Client ID"
        clientIDField.setAccessibilityLabel("Spotify Client ID")
        saveClientIDButton.target = self
        saveClientIDButton.action = #selector(saveClientIDTapped)
        let clientRow = NSStackView(views: [clientIDField, saveClientIDButton])
        clientRow.orientation = .horizontal
        clientRow.spacing = 8
        clientIDField.widthAnchor.constraint(greaterThanOrEqualToConstant: 330).isActive = true

        let redirect = NSTextField(labelWithString: Settings.shared.redirectURI)
        redirect.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        redirect.isSelectable = true
        redirect.setAccessibilityLabel("Spotify redirect URI")
        let copyRedirect = NSButton(title: "Copy", target: self, action: #selector(copyRedirectTapped))
        let redirectRow = NSStackView(views: [redirect, copyRedirect])
        redirectRow.orientation = .horizontal
        redirectRow.spacing = 8

        loginButton.target = self
        loginButton.action = #selector(loginTapped)
        logoutButton.target = self
        logoutButton.action = #selector(logoutTapped)
        let help = NSButton(title: "Spotify Developer Dashboard…", target: self, action: #selector(helpTapped))
        let accountButtons = NSStackView(views: [loginButton, logoutButton, help])
        accountButtons.orientation = .horizontal
        accountButtons.spacing = 8

        retryAccountButton.target = self
        retryAccountButton.action = #selector(retryAccountStorageTapped)
        retryAccountButton.setAccessibilityHelp("Try reading Lyrbar's Spotify credentials from Keychain again.")
        retryAccountButton.isHidden = true
        openKeychainButton.target = self
        openKeychainButton.action = #selector(openKeychainTapped)
        openKeychainButton.isHidden = true
        let recoveryButtons = NSStackView(views: [retryAccountButton, openKeychainButton])
        recoveryButtons.orientation = .horizontal
        recoveryButtons.spacing = 8

        let permissions = info("Lyrbar requests playback state and control access, and permission to change Liked Songs, which only the heart button uses. Library, playlist, top-track, and recent-track access are used only when you explicitly build the local lyrics library.")
        let security = info("Only a Client ID is needed. OAuth tokens are kept in macOS Keychain; Lyrbar never asks for your Spotify password or Client Secret.")
        return [accountStatus, accountDetail, recoveryButtons,
                sectionLabel("Client ID"), clientRow,
                sectionLabel("Redirect URI"), redirectRow,
                sectionLabel("Connection"), accountButtons,
                sectionLabel("Permissions & Security"), permissions, security]
    }

    private func addTab(title: String, symbol: String, introduction: String,
                        controls: [NSView]) {
        let controller = page(title: title, introduction: introduction,
                              controls: controls)
        let item = NSTabViewItem(viewController: controller)
        item.label = title
        item.image = NSImage(systemSymbolName: symbol,
                             accessibilityDescription: "\(title) settings")
        item.image?.isTemplate = true
        tabs.addTabViewItem(item)
    }

    private func page(title: String, introduction: String,
                      controls: [NSView]) -> NSViewController {
        let controller = NSViewController()
        controller.title = title

        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 20, weight: .semibold)
        let intro = info(introduction)
        let stack = NSStackView(views: [heading, intro] + controls)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 26, bottom: 22, right: 26)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let document = TopAlignedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        let scroll = NSScrollView()
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
        for view in [heading, intro] + controls {
            view.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -52).isActive = true
        }
        controller.view = scroll
        return controller
    }

    private func sectionLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text.uppercased())
        label.font = .systemFont(ofSize: 10, weight: .semibold)
        label.textColor = .tertiaryLabelColor
        return label
    }

    private func info(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        label.maximumNumberOfLines = 0
        return label
    }

    private func labelledRow(_ title: String, control: NSView) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.setContentHuggingPriority(.required, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [label, spacer, control])
        row.orientation = .horizontal
        row.alignment = .centerY
        return row
    }

    private func refreshLibraryCount() {
        let count = LyricsStore.shared.trackCount()
        libraryCount.stringValue = "\(count) cached song\(count == 1 ? "" : "s")"
    }

    @objc private func widthPresetChanged() {
        let index = widthPreset.selectedSegment
        guard MenuBarWidthPreset.allCases.indices.contains(index) else { return }
        let width = MenuBarWidthPreset.allCases[index].width
        Settings.shared.width = width
        widthSlider.setValue(width)
        onWidthChanged?(width)
    }

    @objc private func scrollPreferenceChanged() {
        Settings.shared.scrollLongLines = scrollLongLines.state == .on
        onAppearanceChanged?()
    }

    @objc private func alignmentChanged() {
        let index = alignmentPopup.indexOfSelectedItem
        guard LyricTextAlignment.allCases.indices.contains(index) else { return }
        UISettings.shared.lyricAlignment = LyricTextAlignment.allCases[index]
        onAppearanceChanged?()
    }

    @objc private func followPreferenceChanged() {
        UISettings.shared.followLyrics = followLyrics.state == .on
        onAppearanceChanged?()
    }

    @objc private func providerChanged() {
        let index = providerPopup.indexOfSelectedItem
        guard LyricsProviderKind.allCases.indices.contains(index) else { return }
        onProviderChanged?(LyricsProviderKind.allCases[index])
    }

    @objc private func launchAtLoginChanged() {
        do {
            try LaunchAtLogin.set(launchAtLogin.state == .on)
        } catch where !LaunchAtLogin.needsApproval {
            let alert = NSAlert()
            alert.messageText = "Could not change the login item"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        } catch {}
        if launchAtLogin.state == .on, LaunchAtLogin.needsApproval { LaunchAtLogin.openSystemSettings() }
        launchAtLogin.state = LaunchAtLogin.isEnabled ? .on : .off
    }

    @objc private func updatesTapped() { NSWorkspace.shared.open(AppInfo.releases) }
    @objc private func reportTapped() { NSWorkspace.shared.open(AppInfo.issues) }

    @objc private func autoSyncChanged() {
        Settings.shared.autoSync = autoSync.state == .on
        onAutoSyncChanged?()
    }

    @objc private func nudgeGlobalEarlier() { adjustGlobalOffset(by: -100) }
    @objc private func nudgeGlobalLater() { adjustGlobalOffset(by: 100) }
    @objc private func resetGlobalOffset() { adjustGlobalOffset(to: 0) }

    private func adjustGlobalOffset(by delta: Int = 0, to exact: Int? = nil) {
        let value = exact ?? min(max(Settings.shared.globalOffsetMs + delta, -5000), 5000)
        globalOffset.setValue(Double(value))
        onGlobalOffsetChanged?(value)
    }

    @objc private func buildLibraryTapped() { onBuildLibrary?() }
    @objc private func pauseLibraryTapped() { onPauseLibrary?() }
    @objc private func cancelLibraryTapped() { onCancelLibrary?() }

    @objc private func clearLibraryTapped() {
        guard confirm(title: "Clear lyrics and match history?",
                      detail: "Cached lyrics, timing corrections, selected matches, and rejected matches will be removed. Spotify remains connected.",
                      action: "Clear Library") else { return }
        onClearLibrary?()
        refreshLibraryCount()
    }

    @objc private func restoreMatchesTapped() {
        let matches: [LyricsStore.RejectedMatch]
        do {
            matches = try LyricsStore.shared.rejectedMatchesReportingErrors()
        } catch {
            showStorageError(error)
            return
        }
        guard !matches.isEmpty else {
            let alert = NSAlert()
            alert.messageText = "No excluded matches"
            alert.informativeText = "Matches marked as wrong will appear here so you can restore them."
            alert.runModal()
            return
        }

        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 420, height: 26))
        for match in matches {
            let label = match.label?.isEmpty == false ? match.label! : "Unknown match"
            let source = match.source ?? "Unknown provider"
            picker.addItem(withTitle: "\(label) · \(source)")
        }
        picker.setAccessibilityLabel("Excluded lyrics match")

        let alert = NSAlert()
        alert.messageText = "Restore Excluded Lyrics"
        alert.informativeText = "Restored matches can be selected again from Fix Lyrics."
        alert.accessoryView = picker
        alert.addButton(withTitle: "Restore Selected")
        alert.addButton(withTitle: "Restore All")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let index = picker.indexOfSelectedItem
            guard matches.indices.contains(index) else { return }
            let match = matches[index]
            do {
                _ = try LyricsStore.shared.restoreRejectedReportingErrors(
                    match.trackId, fingerprint: match.fingerprint)
                onRejectedMatchesChanged?()
            } catch {
                showStorageError(error)
            }
        case .alertSecondButtonReturn:
            do {
                try LyricsStore.shared.restoreAllRejectedReportingErrors()
                onRejectedMatchesChanged?()
            } catch {
                showStorageError(error)
            }
        default:
            break
        }
    }

    @objc private func deleteAllDataTapped() {
        guard confirm(title: "Delete all local Lyrbar data?",
                      detail: "This removes the lyrics library, match history, timing corrections, Spotify authorization, Client ID, and preferences. This cannot be undone.",
                      action: "Delete All Data") else { return }
        if onDeleteAllData?() == true { close() }
    }

    private func confirm(title: String, detail: String, action: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func showStorageError(_ error: Error) {
        let issue = UserFacingIssue.from(error)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = issue.title
        alert.informativeText = issue.message
        alert.runModal()
    }

    @objc private func saveClientIDTapped() {
        onSaveClientID?(clientIDField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @objc private func copyRedirectTapped() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Settings.shared.redirectURI, forType: .string)
    }

    @objc private func loginTapped() { onLogin?() }
    @objc private func logoutTapped() {
        isAuthorizing ? onCancelLogin?() : onLogout?()
    }
    @objc private func retryAccountStorageTapped() { onRetryAccountStorage?() }
    @objc private func openKeychainTapped() {
        let url = URL(fileURLWithPath: "/System/Applications/Utilities/Keychain Access.app")
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        }
    }
    @objc private func helpTapped() { onHelp?() }
}
