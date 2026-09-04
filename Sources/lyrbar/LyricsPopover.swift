import AppKit

private func playbackTimeDescription(_ milliseconds: Int) -> String {
    let seconds = max(0, milliseconds) / 1000
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
}

/// A lyric line is a real button so Full Keyboard Access and VoiceOver users can
/// seek with the same control as pointer users.
final class LyricRowView: NSButton {
    let timeMs: Int
    private let lyricText: String
    private let textSize: CGFloat
    private let textAlignment: NSTextAlignment
    private let lyricLabel = NSTextField(wrappingLabelWithString: "")
    private let horizontalInset: CGFloat = 18
    private let verticalInset: CGFloat = 6
    private var lastWrapWidth: CGFloat = 0
    var onActivate: ((Int) -> Void)?

    init(line: LyricLine, textSize: CGFloat, alignment: NSTextAlignment) {
        timeMs = line.timeMs
        lyricText = line.text.isEmpty ? "♪" : line.text
        self.textSize = textSize
        textAlignment = alignment
        super.init(frame: .zero)

        target = self
        action = #selector(activateLine)
        bezelStyle = .regularSquare
        isBordered = false
        focusRingType = .exterior
        setButtonType(.momentaryChange)
        title = ""
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // NSButton's attributed title contributes its unwrapped width to the
        // button's intrinsic size. In an NSScrollView document that can make a
        // long lyric expand the entire document beyond the clip view. Keep the
        // native button for activation/focus/accessibility, but render its text
        // in a label whose width is explicitly bounded by the button.
        lyricLabel.translatesAutoresizingMaskIntoConstraints = false
        lyricLabel.maximumNumberOfLines = 0
        lyricLabel.lineBreakMode = .byWordWrapping
        lyricLabel.cell?.wraps = true
        lyricLabel.cell?.usesSingleLineMode = false
        lyricLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        lyricLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        lyricLabel.setAccessibilityElement(false)
        let initialWrapWidth = LyricsPopoverController.standardContentSize.width
            - horizontalInset * 2
        lyricLabel.preferredMaxLayoutWidth = initialWrapWidth
        lastWrapWidth = initialWrapWidth
        addSubview(lyricLabel)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(
                lessThanOrEqualToConstant: LyricsPopoverController.standardContentSize.width),
            lyricLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: horizontalInset),
            lyricLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -horizontalInset),
            lyricLabel.topAnchor.constraint(equalTo: topAnchor, constant: verticalInset),
            lyricLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -verticalInset),
        ])

        setAccessibilityLabel(lyricText)
        setAccessibilityHelp("Seek playback to \(playbackTimeDescription(timeMs)).")
        setAccessibilityIdentifier("lyric-line-\(timeMs)")
        updateStyle(active: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    func setActive(_ active: Bool) {
        updateStyle(active: active)
        setAccessibilitySelected(active)
        setAccessibilityValue(active ? "Current lyric at \(playbackTimeDescription(timeMs))" :
                                        "Lyric at \(playbackTimeDescription(timeMs))")
    }

    private func updateStyle(active: Bool) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = textAlignment
        paragraph.lineBreakMode = .byWordWrapping
        lyricLabel.attributedStringValue = NSAttributedString(
            string: lyricText,
            attributes: [
                .font: NSFont.systemFont(ofSize: textSize, weight: active ? .semibold : .regular),
                .foregroundColor: active ? NSColor.labelColor : NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph,
            ]
        )
        invalidateIntrinsicContentSize()
    }

    @objc private func activateLine() { onActivate?(timeMs) }

    /// A lyric row deliberately has no intrinsic width. Its width always comes
    /// from the scroll view, while its height is measured for that width.
    override var intrinsicContentSize: NSSize {
        let wrapWidth = max(1, resolvedWrapWidth)
        let textBounds = lyricLabel.attributedStringValue.boundingRect(
            with: NSSize(width: wrapWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        return NSSize(
            width: NSView.noIntrinsicMetric,
            height: max(1, ceil(textBounds.height)) + verticalInset * 2
        )
    }

    override func layout() {
        let wrapWidth = resolvedWrapWidth
        if wrapWidth > 0, abs(wrapWidth - lastWrapWidth) > 0.5 {
            lastWrapWidth = wrapWidth
            lyricLabel.preferredMaxLayoutWidth = wrapWidth
            invalidateIntrinsicContentSize()
        }
        super.layout()
    }

    /// The label must not intercept pointer events intended for the button.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    private var resolvedWrapWidth: CGFloat {
        let laidOutWidth = bounds.width - horizontalInset * 2
        let maximumWidth = LyricsPopoverController.standardContentSize.width
            - horizontalInset * 2
        if laidOutWidth > 0 { return min(laidOutWidth, maximumWidth) }
        if lastWrapWidth > 0 { return lastWrapWidth }
        return maximumWidth
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

/// Top-down coordinates make scroll-to-line calculations intuitive.
private final class FlippedStackView: NSStackView {
    override var isFlipped: Bool { true }
}

/// Keeps trackpad momentum and elastic scrolling from moving lyrics sideways.
private final class VerticalOnlyClipView: NSClipView {
    private var documentOriginX: CGFloat { documentView?.frame.minX ?? 0 }

    override func scroll(to newOrigin: NSPoint) {
        super.scroll(to: NSPoint(x: documentOriginX, y: newOrigin.y))
    }

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var constrained = super.constrainBoundsRect(proposedBounds)
        constrained.origin.x = documentOriginX
        return constrained
    }
}

private final class LyricsScrollView: NSScrollView {
    var onUserScroll: (() -> Void)?

    override func scrollWheel(with event: NSEvent) {
        onUserScroll?()
        super.scrollWheel(with: event)
    }

    override func keyDown(with event: NSEvent) {
        // Arrow, Page Up/Down, Home, End, and Space can all move a scroll view
        // without producing a scroll-wheel event.
        let scrollKeys: Set<UInt16> = [49, 115, 116, 119, 121, 125, 126]
        if scrollKeys.contains(event.keyCode) { onUserScroll?() }
        super.keyDown(with: event)
    }
}

/// A native slider provides keyboard and accessibility semantics. Pointer drags
/// preview locally, then issue exactly one seek after tracking finishes.
private final class ProgressSlider: NSSlider {
    var onPreview: ((CGFloat) -> Void)?
    var onCommit: ((CGFloat) -> Void)?
    private(set) var isUserScrubbing = false
    private var durationMs = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        minValue = 0
        maxValue = 1
        doubleValue = 0
        isContinuous = true
        controlSize = .small
        target = self
        action = #selector(changed)
        setAccessibilityLabel("Playback position")
        setAccessibilityHelp("Use the arrow keys to seek, or drag to preview a position.")
        updateAccessibilityValue()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {
        isUserScrubbing = true
        super.mouseDown(with: event)
        isUserScrubbing = false
        onCommit?(CGFloat(doubleValue))
    }

    func update(fraction: CGFloat, durationMs: Int) {
        self.durationMs = durationMs
        guard !isUserScrubbing else { return }
        doubleValue = Double(max(0, min(1, fraction)))
        updateAccessibilityValue()
    }

    @objc private func changed() {
        updateAccessibilityValue()
        onPreview?(CGFloat(doubleValue))
        // Keyboard and VoiceOver changes do not enter mouse tracking.
        if !isUserScrubbing { onCommit?(CGFloat(doubleValue)) }
    }

    private func updateAccessibilityValue() {
        let position = Int(Double(durationMs) * doubleValue)
        setAccessibilityValueDescription(
            "\(playbackTimeDescription(position)) of \(playbackTimeDescription(durationMs))"
        )
    }
}

enum LyricsPopoverAccountState: Equatable {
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

private final class CandidateButton: NSButton {
    let candidateIndex: Int

    init(candidate: LyricsResult, index: Int, selected: Bool) {
        candidateIndex = index
        super.init(frame: .zero)
        bezelStyle = .rounded
        alignment = .left
        font = .systemFont(ofSize: 11)
        cell?.wraps = true
        cell?.lineBreakMode = .byWordWrapping
        let preview = Self.preview(candidate)
        let badge = candidate.synced ? "Synced" : "Text only"
        let marker = selected ? "✓ " : ""
        title = "\(marker)\(candidate.label)\n\(candidate.source) · \(badge)\n\(preview)"
        toolTip = title
        setAccessibilityLabel("\(selected ? "Selected, " : "")\(candidate.label), \(candidate.source), \(badge). \(preview)")
        setAccessibilityHelp("Select this lyrics match.")
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func preview(_ candidate: LyricsResult) -> String {
        let text = candidate.lines.first(where: { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty })?.text
            ?? candidate.plain?.split(separator: "\n").first.map(String.init)
            ?? "No preview available"
        let compact = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return compact.count > 72 ? String(compact.prefix(69)) + "…" : compact
    }
}

@MainActor
private final class MatchPickerController: NSViewController {
    var onSelect: ((Int) -> Void)?
    var onWrong: (() -> Void)?
    var onUndo: (() -> Void)?
    var onReload: (() -> Void)?
    var onSettings: (() -> Void)?

    private let candidates: [LyricsResult]
    private let selectedIndex: Int
    private let canUndo: Bool

    init(candidates: [LyricsResult], selectedIndex: Int, canUndo: Bool) {
        self.candidates = candidates
        self.selectedIndex = selectedIndex
        self.canUndo = canUndo
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let visibleRows = max(1, min(5, candidates.count))
        let height = CGFloat(150 + visibleRows * 72)
        preferredContentSize = NSSize(width: 380, height: min(520, height))
        let root = NSView(frame: NSRect(origin: .zero, size: preferredContentSize))

        let title = NSTextField(labelWithString: "Choose Lyrics")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        let detail = NSTextField(wrappingLabelWithString:
            candidates.isEmpty
                ? "No matches are available yet. Reload or choose another provider in Lyrics Settings."
                : "Compare the provider, match label, and lyric preview before selecting.")
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor

        let list = FlippedStackView()
        list.orientation = .vertical
        list.spacing = 8
        list.alignment = .leading
        list.translatesAutoresizingMaskIntoConstraints = false

        if candidates.isEmpty {
            let none = NSTextField(labelWithString: "No lyric matches")
            none.textColor = .tertiaryLabelColor
            none.alignment = .center
            list.addArrangedSubview(none)
            none.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        } else {
            for (index, candidate) in candidates.enumerated() {
                let button = CandidateButton(candidate: candidate,
                                             index: index,
                                             selected: index == selectedIndex)
                button.target = self
                button.action = #selector(candidateTapped(_:))
                list.addArrangedSubview(button)
                NSLayoutConstraint.activate([
                    button.widthAnchor.constraint(equalTo: list.widthAnchor),
                    button.heightAnchor.constraint(equalToConstant: 64),
                ])
            }
        }

        let scroll = NSScrollView()
        scroll.contentView = VerticalOnlyClipView()
        scroll.documentView = list
        scroll.hasVerticalScroller = candidates.count > 5
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        list.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true

        let wrong = NSButton(title: "Wrong Match", target: self, action: #selector(wrongTapped))
        wrong.bezelStyle = .rounded
        wrong.isEnabled = candidates.indices.contains(selectedIndex)
        wrong.toolTip = "Exclude this match. You can undo the change."
        wrong.setAccessibilityHelp("Excludes the current lyrics match and shows an Undo action.")

        let undo = NSButton(title: "Undo", target: self, action: #selector(undoTapped))
        undo.bezelStyle = .rounded
        undo.isEnabled = canUndo

        let reload = NSButton(title: "Reload", target: self, action: #selector(reloadTapped))
        reload.bezelStyle = .rounded
        let settings = NSButton(title: "Lyrics Settings…", target: self, action: #selector(settingsTapped))
        settings.bezelStyle = .rounded

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actions = NSStackView(views: [wrong, undo, spacer, reload, settings])
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 8

        let layout = NSStackView(views: [title, detail, scroll, actions])
        layout.orientation = .vertical
        layout.alignment = .leading
        layout.spacing = 10
        layout.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        layout.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(layout)
        NSLayoutConstraint.activate([
            layout.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            layout.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            layout.topAnchor.constraint(equalTo: root.topAnchor),
            layout.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            title.widthAnchor.constraint(equalTo: layout.widthAnchor, constant: -28),
            detail.widthAnchor.constraint(equalTo: layout.widthAnchor, constant: -28),
            scroll.widthAnchor.constraint(equalTo: layout.widthAnchor, constant: -28),
            actions.widthAnchor.constraint(equalTo: layout.widthAnchor, constant: -28),
        ])
        view = root
    }

    @objc private func candidateTapped(_ sender: CandidateButton) { onSelect?(sender.candidateIndex) }
    @objc private func wrongTapped() { onWrong?() }
    @objc private func undoTapped() { onUndo?() }
    @objc private func reloadTapped() { onReload?() }
    @objc private func settingsTapped() { onSettings?() }
}

@MainActor
final class LyricsPopoverController: NSViewController {
    static let standardContentSize = NSSize(width: 420, height: 540)
    static let compactContentSize = NSSize(width: 420, height: 320)
    static let loadingContentSize = NSSize(width: 420, height: 400)

    private weak var engine: LyricsEngine?
    var accountState: LyricsPopoverAccountState = .needsClientID

    var onSeek: ((Int) -> Void)?
    var onSelectMatch: ((Int) -> Void)?
    var onTrash: (() -> Bool)?
    var onUndoWrongLyrics: ((String, String) -> Bool)?
    var onReloadLyrics: (() -> Void)?
    var onResume: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onPlayPause: (() -> Void)?
    var onNext: (() -> Void)?
    var onShowDevices: ((NSView) -> Void)?
    var onCopySongLink: (() -> Bool)?
    var onShowSettings: ((PreferencesSection?) -> Void)?
    var onLogin: (() -> Void)?
    var onCancelLogin: (() -> Void)?
    var onHelp: (() -> Void)?
    var onOpenSpotify: (() -> Void)?
    var onRetry: (() -> Void)?
    var onPreferredContentSizeChange: ((NSSize) -> Void)?

    private let header = NSView()
    private let artwork = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "Lyrbar")
    private let artistLabel = NSTextField(labelWithString: "")
    private let sourceLabel = NSTextField(labelWithString: "")

    private let transportSection = NSStackView()
    private let prevButton = NSButton()
    private let playPauseButton = NSButton()
    private let nextTrackButton = NSButton()
    private let progressSlider = ProgressSlider()
    private let elapsedLabel = NSTextField(labelWithString: "0:00")
    private let durationLabel = NSTextField(labelWithString: "0:00")

    private let issueBanner = NSStackView()
    private let issueLabel = NSTextField(wrappingLabelWithString: "")
    private let issueRetryButton = NSButton(title: "Retry", target: nil, action: nil)

    private let contentHost = NSView()
    private let scrollView = LyricsScrollView()
    private let lyricsStack = FlippedStackView()
    private let stateStack = NSStackView()
    private let stateIcon = NSImageView()
    private let stateTitleLabel = NSTextField(labelWithString: "")
    private let stateDetailLabel = NSTextField(wrappingLabelWithString: "")
    private let primaryStateButton = NSButton()
    private let secondaryStateButton = NSButton()
    private let returnToCurrentButton = NSButton(title: "Return to Current Lyric", target: nil, action: nil)
    private var rows: [LyricRowView] = []

    private let footer = NSStackView()
    private let upNextIcon = NSImageView()
    private let upNextLabel = NSTextField(labelWithString: "")
    private let upNextRow = NSStackView()
    private let undoLabel = NSTextField(labelWithString: "Lyrics match excluded")
    private let undoButton = NSButton(title: "Undo", target: nil, action: nil)
    private let undoRow = NSStackView()
    private let fixLyricsButton = NSButton()
    private let deviceButton = NSButton()
    private let copyLinkButton = NSButton()
    private let settingsButton = NSButton()

    private var artURLLoaded: String?
    private var refreshTimer: Timer?
    private var copyFeedbackTimer: Timer?
    private var artworkTask: URLSessionDataTask?
    private var highlightedRowIndex: Int?
    private var isFollowingLyrics = UISettings.shared.followLyrics
    private var followTrackId: String?
    private var undoTrackId: String?
    private var undoFingerprint: String?
    private var matchPopover: NSPopover?
    private var statePrimaryAction: (() -> Void)?
    private var stateSecondaryAction: (() -> Void)?

    private static let placeholder: NSImage? = {
        let config = NSImage.SymbolConfiguration(pointSize: 22, weight: .light)
        return NSImage(systemSymbolName: "music.note", accessibilityDescription: "Album artwork")?
            .withSymbolConfiguration(config)
    }()

    init(engine: LyricsEngine) {
        self.engine = engine
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        refreshTimer?.invalidate()
        copyFeedbackTimer?.invalidate()
        artworkTask?.cancel()
    }

    override func loadView() {
        preferredContentSize = Self.compactContentSize
        let root = NSView(frame: NSRect(origin: .zero, size: preferredContentSize))

        // NSPopover sizes its window from `preferredContentSize`, but AppKit can
        // still enlarge the controller view to satisfy a descendant's fitting
        // width. A long lyric then lays out in that wider, hidden view while the
        // popover continues clipping at 420 points. Make the product's fixed
        // popover width an explicit Auto Layout contract so wrapping determines
        // row height instead of resizing the entire hierarchy.
        root.widthAnchor.constraint(equalToConstant: Self.standardContentSize.width).isActive = true

        configureHeader()
        configureTransport()
        configureIssueBanner()
        configureContent()
        configureFooter()

        let topDivider = NSBox()
        topDivider.boxType = .separator
        let bottomDivider = NSBox()
        bottomDivider.boxType = .separator

        let layout = NSStackView(views: [header, transportSection, topDivider, issueBanner,
                                         contentHost, bottomDivider, footer])
        layout.orientation = .vertical
        layout.alignment = .leading
        layout.spacing = 0
        layout.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(layout)

        NSLayoutConstraint.activate([
            layout.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            layout.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            layout.topAnchor.constraint(equalTo: root.topAnchor),
            layout.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            header.widthAnchor.constraint(equalTo: layout.widthAnchor),
            transportSection.widthAnchor.constraint(equalTo: layout.widthAnchor),
            topDivider.widthAnchor.constraint(equalTo: layout.widthAnchor, constant: -16),
            issueBanner.widthAnchor.constraint(equalTo: layout.widthAnchor),
            contentHost.widthAnchor.constraint(equalTo: layout.widthAnchor),
            contentHost.heightAnchor.constraint(greaterThanOrEqualToConstant: 118),
            bottomDivider.widthAnchor.constraint(equalTo: layout.widthAnchor, constant: -16),
            footer.widthAnchor.constraint(equalTo: layout.widthAnchor),
        ])

        view = root
    }

    private func configureHeader() {
        header.translatesAutoresizingMaskIntoConstraints = false
        header.heightAnchor.constraint(equalToConstant: 76).isActive = true

        artwork.translatesAutoresizingMaskIntoConstraints = false
        artwork.wantsLayer = true
        artwork.layer?.cornerRadius = 8
        artwork.layer?.masksToBounds = true
        artwork.imageScaling = .scaleProportionallyUpOrDown
        artwork.image = Self.placeholder
        artwork.contentTintColor = .tertiaryLabelColor
        artwork.setAccessibilityLabel("Album artwork")
        header.addSubview(artwork)

        titleLabel.font = .systemFont(ofSize: 15, weight: .bold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        artistLabel.font = .systemFont(ofSize: 12)
        artistLabel.textColor = .secondaryLabelColor
        artistLabel.lineBreakMode = .byTruncatingTail
        artistLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sourceLabel.font = .systemFont(ofSize: 10)
        sourceLabel.textColor = .tertiaryLabelColor
        sourceLabel.lineBreakMode = .byTruncatingTail
        sourceLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let labels = NSStackView(views: [titleLabel, artistLabel, sourceLabel])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 1
        labels.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(labels)

        NSLayoutConstraint.activate([
            artwork.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 14),
            artwork.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            artwork.widthAnchor.constraint(equalToConstant: 52),
            artwork.heightAnchor.constraint(equalToConstant: 52),
            labels.leadingAnchor.constraint(equalTo: artwork.trailingAnchor, constant: 12),
            labels.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -14),
            labels.centerYAnchor.constraint(equalTo: artwork.centerYAnchor),
        ])
    }

    private func configureTransport() {
        configureTransportButton(prevButton, symbol: "backward.fill", title: "Previous Track",
                                 size: 13, action: #selector(prevTapped))
        configureTransportButton(playPauseButton, symbol: "play.fill", title: "Play",
                                 size: 19, action: #selector(playPauseTapped))
        configureTransportButton(nextTrackButton, symbol: "forward.fill", title: "Next Track",
                                 size: 13, action: #selector(nextTrackTapped))

        let buttons = NSStackView(views: [prevButton, playPauseButton, nextTrackButton])
        buttons.orientation = .horizontal
        buttons.spacing = 26
        buttons.alignment = .centerY

        for label in [elapsedLabel, durationLabel] {
            label.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
            label.textColor = .tertiaryLabelColor
        }
        durationLabel.alignment = .right
        elapsedLabel.setContentHuggingPriority(.required, for: .horizontal)
        durationLabel.setContentHuggingPriority(.required, for: .horizontal)
        progressSlider.translatesAutoresizingMaskIntoConstraints = false
        progressSlider.onPreview = { [weak self] fraction in self?.previewScrub(fraction) }
        progressSlider.onCommit = { [weak self] fraction in self?.commitScrub(fraction) }

        let progress = NSStackView(views: [elapsedLabel, progressSlider, durationLabel])
        progress.orientation = .horizontal
        progress.spacing = 8
        progress.alignment = .centerY
        progress.translatesAutoresizingMaskIntoConstraints = false

        transportSection.orientation = .vertical
        transportSection.alignment = .centerX
        transportSection.spacing = 8
        transportSection.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 10, right: 14)
        transportSection.addArrangedSubview(buttons)
        transportSection.addArrangedSubview(progress)
        progress.widthAnchor.constraint(equalTo: transportSection.widthAnchor, constant: -28).isActive = true
    }

    private func configureTransportButton(_ button: NSButton, symbol: String, title: String,
                                          size: CGFloat, action: Selector) {
        button.bezelStyle = .regularSquare
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.contentTintColor = .labelColor
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
            .withSymbolConfiguration(config)
        button.target = self
        button.action = action
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 32),
            button.heightAnchor.constraint(equalToConstant: 30),
        ])
    }

    private func configureIssueBanner() {
        let icon = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle.fill",
                                             accessibilityDescription: "Warning") ?? NSImage())
        icon.contentTintColor = .systemOrange
        icon.setAccessibilityElement(false)
        issueLabel.font = .systemFont(ofSize: 11)
        issueLabel.textColor = .secondaryLabelColor
        issueLabel.maximumNumberOfLines = 3
        issueRetryButton.target = self
        issueRetryButton.action = #selector(retryTapped)
        issueRetryButton.bezelStyle = .rounded
        issueRetryButton.controlSize = .small

        issueBanner.orientation = .horizontal
        issueBanner.alignment = .centerY
        issueBanner.spacing = 8
        issueBanner.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
        issueBanner.addArrangedSubview(icon)
        issueBanner.addArrangedSubview(issueLabel)
        issueBanner.addArrangedSubview(issueRetryButton)
        issueLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        issueBanner.isHidden = true
    }

    private func configureContent() {
        contentHost.translatesAutoresizingMaskIntoConstraints = false

        lyricsStack.orientation = .vertical
        lyricsStack.alignment = .centerX
        lyricsStack.spacing = 2
        lyricsStack.translatesAutoresizingMaskIntoConstraints = false
        lyricsStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        lyricsStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.contentView = VerticalOnlyClipView()
        scrollView.documentView = lyricsStack
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.horizontalScrollElasticity = .none
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.setAccessibilityLabel("Lyrics")
        scrollView.onUserScroll = { [weak self] in self?.pauseFollowingForManualScroll() }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(userDidStartLiveScroll),
            name: NSScrollView.willStartLiveScrollNotification,
            object: scrollView
        )
        contentHost.addSubview(scrollView)

        stateIcon.contentTintColor = .secondaryLabelColor
        stateIcon.setAccessibilityElement(false)
        stateTitleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        stateTitleLabel.alignment = .center
        stateDetailLabel.font = .systemFont(ofSize: 12)
        stateDetailLabel.textColor = .secondaryLabelColor
        stateDetailLabel.alignment = .center
        stateDetailLabel.maximumNumberOfLines = 0
        primaryStateButton.bezelStyle = .rounded
        primaryStateButton.keyEquivalent = "\r"
        primaryStateButton.target = self
        primaryStateButton.action = #selector(primaryStateTapped)
        secondaryStateButton.bezelStyle = .rounded
        secondaryStateButton.target = self
        secondaryStateButton.action = #selector(secondaryStateTapped)

        stateStack.orientation = .vertical
        stateStack.alignment = .centerX
        stateStack.spacing = 8
        stateStack.translatesAutoresizingMaskIntoConstraints = false
        stateStack.addArrangedSubview(stateIcon)
        stateStack.addArrangedSubview(stateTitleLabel)
        stateStack.addArrangedSubview(stateDetailLabel)
        stateStack.addArrangedSubview(primaryStateButton)
        stateStack.addArrangedSubview(secondaryStateButton)
        contentHost.addSubview(stateStack)

        returnToCurrentButton.target = self
        returnToCurrentButton.action = #selector(returnToCurrentTapped)
        returnToCurrentButton.bezelStyle = .roundRect
        returnToCurrentButton.controlSize = .small
        returnToCurrentButton.setAccessibilityHelp("Resume automatic lyric scrolling.")
        returnToCurrentButton.translatesAutoresizingMaskIntoConstraints = false
        returnToCurrentButton.isHidden = true
        contentHost.addSubview(returnToCurrentButton)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: contentHost.topAnchor, constant: 6),
            scrollView.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor, constant: -6),
            lyricsStack.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            stateStack.centerXAnchor.constraint(equalTo: contentHost.centerXAnchor),
            stateStack.centerYAnchor.constraint(equalTo: contentHost.centerYAnchor),
            stateStack.widthAnchor.constraint(equalTo: contentHost.widthAnchor, constant: -48),
            stateStack.topAnchor.constraint(greaterThanOrEqualTo: contentHost.topAnchor, constant: 14),
            stateStack.bottomAnchor.constraint(lessThanOrEqualTo: contentHost.bottomAnchor, constant: -14),
            stateDetailLabel.widthAnchor.constraint(equalTo: stateStack.widthAnchor),
            returnToCurrentButton.topAnchor.constraint(equalTo: contentHost.topAnchor, constant: 10),
            returnToCurrentButton.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: -12),
        ])
    }

    private func configureFooter() {
        let iconConfig = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        upNextIcon.image = NSImage(systemSymbolName: "forward.end",
                                   accessibilityDescription: "Up next")?.withSymbolConfiguration(iconConfig)
        upNextIcon.contentTintColor = .tertiaryLabelColor
        upNextIcon.setAccessibilityElement(false)
        upNextLabel.font = .systemFont(ofSize: 11)
        upNextLabel.textColor = .secondaryLabelColor
        upNextLabel.lineBreakMode = .byTruncatingTail
        upNextLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        upNextRow.orientation = .horizontal
        upNextRow.spacing = 5
        upNextRow.alignment = .centerY
        upNextRow.addArrangedSubview(upNextIcon)
        upNextRow.addArrangedSubview(upNextLabel)
        upNextRow.isHidden = true

        undoLabel.font = .systemFont(ofSize: 11)
        undoLabel.textColor = .secondaryLabelColor
        undoButton.target = self
        undoButton.action = #selector(undoWrongLyricsTapped)
        undoButton.bezelStyle = .inline
        undoButton.controlSize = .small
        undoRow.orientation = .horizontal
        undoRow.alignment = .centerY
        undoRow.spacing = 8
        undoRow.addArrangedSubview(undoLabel)
        undoRow.addArrangedSubview(undoButton)
        undoRow.isHidden = true

        configureFooterButton(fixLyricsButton, title: "Fix Lyrics…", symbol: "music.note.list",
                              action: #selector(fixLyricsTapped))
        configureFooterButton(deviceButton, title: "Device", symbol: "airplayaudio",
                              action: #selector(deviceTapped))
        configureFooterButton(copyLinkButton, title: "", symbol: "link",
                              action: #selector(copyLinkTapped), accessibilityTitle: "Copy Spotify Song Link")
        configureFooterButton(settingsButton, title: "Settings", symbol: "gearshape",
                              action: #selector(settingsTapped))

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actions = NSStackView(views: [fixLyricsButton, deviceButton, spacer, copyLinkButton, settingsButton])
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 8

        footer.orientation = .vertical
        footer.alignment = .leading
        footer.spacing = 6
        footer.edgeInsets = NSEdgeInsets(top: 6, left: 14, bottom: 8, right: 14)
        footer.addArrangedSubview(upNextRow)
        footer.addArrangedSubview(undoRow)
        footer.addArrangedSubview(actions)
        for row in [upNextRow, undoRow, actions] {
            row.widthAnchor.constraint(equalTo: footer.widthAnchor, constant: -28).isActive = true
        }
    }

    private func configureFooterButton(_ button: NSButton, title: String, symbol: String,
                                       action: Selector, accessibilityTitle: String? = nil) {
        button.title = title
        button.bezelStyle = .roundRect
        button.controlSize = .small
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        let label = accessibilityTitle ?? title.replacingOccurrences(of: "…", with: "")
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(config)
        button.target = self
        button.action = action
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        startRefresh()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        stopRefresh()
        matchPopover?.performClose(nil)
        matchPopover = nil
    }

    private func startRefresh() {
        stopRefresh()
        updateTransport()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updateTransport()
                if let state = self.engine?.state {
                    self.updateIssueBanner(for: state)
                }
            }
        }
    }

    private func stopRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    func reload() {
        guard isViewLoaded, let engine else { return }
        clearLyrics()
        updateHeader()
        updateTransport()
        updateUpNext(engine.isSuspended ? nil : engine.upNext)
        updateIssueBanner(for: engine.state)

        fixLyricsButton.isEnabled = engine.nowPlaying != nil
        deviceButton.isEnabled = accountState == .ready
        copyLinkButton.isEnabled = engine.nowPlaying != nil
        fixLyricsButton.isHidden = engine.nowPlaying == nil
        deviceButton.isHidden = engine.nowPlaying == nil
        copyLinkButton.isHidden = engine.nowPlaying == nil

        if followTrackId != engine.nowPlaying?.trackId {
            followTrackId = engine.nowPlaying?.trackId
            isFollowingLyrics = UISettings.shared.followLyrics
            returnToCurrentButton.isHidden = isFollowingLyrics || engine.lines.isEmpty
            if undoTrackId != followTrackId { hideUndo() }
        }

        if accountState != .ready {
            renderAccountState()
            setPreferredContentSize(Self.compactContentSize)
            return
        }

        switch engine.state {
        case .suspended:
            showState(symbol: "pause.circle", title: "Syncing paused",
                      detail: "Lyrbar paused after ten minutes without active playback. It checks Spotify every two minutes and resumes automatically when playback starts.",
                      primary: "Resume Syncing", primaryAction: { [weak self] in self?.onResume?() },
                      secondary: "Open Spotify", secondaryAction: { [weak self] in self?.onOpenSpotify?() })
            setPreferredContentSize(Self.compactContentSize)
            return
        case .connecting where engine.nowPlaying == nil:
            showState(symbol: "arrow.triangle.2.circlepath", title: "Connecting to Spotify",
                      detail: "Checking your active playback device…",
                      primary: "Retry", primaryAction: { [weak self] in self?.onRetry?() })
            setPreferredContentSize(Self.compactContentSize)
            return
        case .failed(let issue) where engine.nowPlaying == nil:
            showIssueState(issue)
            setPreferredContentSize(Self.compactContentSize)
            return
        case .stale(_, let issue) where engine.nowPlaying == nil:
            showIssueState(issue)
            setPreferredContentSize(Self.compactContentSize)
            return
        default:
            break
        }

        guard engine.nowPlaying != nil else {
            showState(symbol: "music.note", title: "Ready for Lyrics",
                      detail: "Start playback in Spotify and lyrics will appear here.",
                      primary: "Open Spotify", primaryAction: { [weak self] in self?.onOpenSpotify?() },
                      secondary: "Retry", secondaryAction: { [weak self] in self?.onRetry?() })
            setPreferredContentSize(Self.compactContentSize)
            return
        }

        if engine.isLoadingLyrics {
            showState(symbol: "text.magnifyingglass", title: "Finding Lyrics",
                      detail: "Searching \(Settings.shared.provider.display) for the best match…",
                      primary: "Lyrics Settings…", primaryAction: { [weak self] in self?.onShowSettings?(.lyrics) })
            setPreferredContentSize(Self.loadingContentSize)
            return
        }

        if !engine.lines.isEmpty {
            showSyncedLyrics(engine.lines)
            setPreferredContentSize(Self.standardContentSize)
            highlight(engine.currentLineIndex)
            return
        }

        if let plain = engine.current?.plain, engine.current?.synced == false {
            showPlainLyrics(plain)
            setPreferredContentSize(Self.standardContentSize)
            return
        }

        let hasAlternatives = engine.candidates.count > 1
        showState(symbol: "text.badge.xmark", title: "No Synced Lyrics Found",
                  detail: hasAlternatives
                    ? "Other matches are available. Compare them before choosing one."
                    : "Reload this song or choose another provider in Lyrics Settings.",
                  primary: hasAlternatives ? "Choose Another Match…" : "Reload Lyrics",
                  primaryAction: { [weak self] in
                      guard let self else { return }
                      hasAlternatives ? self.showMatchPicker() : self.onReloadLyrics?()
                  },
                  secondary: "Lyrics Settings…", secondaryAction: { [weak self] in self?.onShowSettings?(.lyrics) })
        setPreferredContentSize(Self.loadingContentSize)
    }

    private func updateHeader() {
        guard let engine else { return }
        if let nowPlaying = engine.nowPlaying {
            titleLabel.stringValue = nowPlaying.title
            titleLabel.toolTip = nowPlaying.title
            artistLabel.stringValue = nowPlaying.artist
            let playbackState = nowPlaying.isPlaying ? "" : " · paused"
            sourceLabel.stringValue = engine.current.map {
                "\($0.source) · \($0.synced ? "synced" : "text only")\(playbackState)"
            } ?? (nowPlaying.isPlaying ? "" : "Paused")
            artwork.setAccessibilityLabel("Album artwork for \(nowPlaying.album)")
            loadArtwork(nowPlaying.artworkURL)
        } else {
            titleLabel.stringValue = "Lyrbar"
            titleLabel.toolTip = nil
            artistLabel.stringValue = accountState == .ready ? "Spotify lyrics at a glance" : "Complete setup to begin"
            sourceLabel.stringValue = ""
            artwork.image = Self.placeholder
            artwork.setAccessibilityLabel("Lyrbar")
            artURLLoaded = nil
        }
    }

    private func updateTransport() {
        guard isViewLoaded, let engine else { return }
        let nowPlaying = engine.nowPlaying
        transportSection.isHidden = nowPlaying == nil || engine.isSuspended
        let isPlaying = nowPlaying?.isPlaying ?? false
        let actionTitle = isPlaying ? "Pause" : "Play"
        let symbol = isPlaying ? "pause.fill" : "play.fill"
        let config = NSImage.SymbolConfiguration(pointSize: 19, weight: .medium)
        playPauseButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: actionTitle)?
            .withSymbolConfiguration(config)
        playPauseButton.toolTip = actionTitle
        playPauseButton.setAccessibilityLabel(actionTitle)

        guard let nowPlaying, nowPlaying.durationMs > 0 else {
            progressSlider.update(fraction: 0, durationMs: 0)
            elapsedLabel.stringValue = "0:00"
            durationLabel.stringValue = "0:00"
            return
        }
        guard !progressSlider.isUserScrubbing else { return }
        let position = max(0, min(engine.playbackPosition(), nowPlaying.durationMs))
        progressSlider.update(fraction: CGFloat(position) / CGFloat(nowPlaying.durationMs),
                              durationMs: nowPlaying.durationMs)
        elapsedLabel.stringValue = playbackTimeDescription(position)
        durationLabel.stringValue = playbackTimeDescription(nowPlaying.durationMs)
    }

    private func previewScrub(_ fraction: CGFloat) {
        guard let duration = engine?.nowPlaying?.durationMs, duration > 0 else { return }
        elapsedLabel.stringValue = playbackTimeDescription(Int(fraction * CGFloat(duration)))
    }

    private func commitScrub(_ fraction: CGFloat) {
        guard let duration = engine?.nowPlaying?.durationMs, duration > 0 else { return }
        onSeek?(Int(fraction * CGFloat(duration)))
    }

    private func updateIssueBanner(for state: LyricsEngineState) {
        let issue: UserFacingIssue?
        let lastUpdated: Date?
        switch state {
        case .stale(let date, let value) where engine?.nowPlaying != nil:
            issue = value
            lastUpdated = date
        case .failed(let value) where engine?.nowPlaying != nil:
            issue = value
            lastUpdated = nil
        default:
            issue = nil
            lastUpdated = nil
        }
        guard let issue else {
            issueBanner.isHidden = true
            return
        }
        let suffix: String
        if let lastUpdated {
            let seconds = max(0, Int(Date().timeIntervalSince(lastUpdated)))
            suffix = " · last updated \(seconds)s ago"
        } else {
            suffix = ""
        }
        issueLabel.stringValue = "\(issue.title)\(suffix)\n\(issue.message)"
        issueLabel.toolTip = issue.message
        issueRetryButton.title = issue.recoveryTitle ?? "Retry"
        issueRetryButton.isHidden = issue.recoveryTitle == nil
        issueBanner.isHidden = false
    }

    private func renderAccountState() {
        switch accountState {
        case .needsClientID:
            showState(symbol: "key", title: "Finish Spotify Setup",
                      detail: "Add the Client ID from your Spotify developer app. Your secret is never required.",
                      primary: "Open Account Settings…", primaryAction: { [weak self] in self?.onShowSettings?(.account) },
                      secondary: "How to Get a Client ID", secondaryAction: { [weak self] in self?.onHelp?() })
        case .needsLogin:
            showState(symbol: "person.crop.circle.badge.plus", title: "Connect Spotify",
                      detail: "Authorize playback access to show synchronized lyrics.",
                      primary: "Log In to Spotify…", primaryAction: { [weak self] in self?.onLogin?() },
                      secondary: "Account Settings…", secondaryAction: { [weak self] in self?.onShowSettings?(.account) })
        case .needsReauthorization:
            showState(symbol: "person.crop.circle.badge.exclamationmark",
                      title: "Reconnect Spotify",
                      detail: "This version adds profile access only to verify playlist ownership during library builds. Approve it once to continue; existing credentials stay in Keychain until login succeeds.",
                      primary: "Reconnect Spotify…", primaryAction: { [weak self] in self?.onLogin?() },
                      secondary: "Account Settings…", secondaryAction: { [weak self] in self?.onShowSettings?(.account) })
        case .authorizing:
            showState(symbol: "safari", title: "Finish in Your Browser",
                      detail: "Approve Spotify access within three minutes. Lyrbar is securely waiting on this Mac only.",
                      primary: "Cancel Login", primaryAction: { [weak self] in self?.onCancelLogin?() },
                      secondary: "Account Settings…", secondaryAction: { [weak self] in self?.onShowSettings?(.account) })
        case .storageFailure(let issue):
            showState(symbol: "key.slash", title: issue.title,
                      detail: issue.message,
                      primary: "Open Account Settings…",
                      primaryAction: { [weak self] in self?.onShowSettings?(.account) })
        case .ready:
            break
        }
    }

    private func showIssueState(_ issue: UserFacingIssue) {
        let primaryAction: (() -> Void)? = issue.category == .authentication
            ? { [weak self] in self?.onLogin?() }
            : { [weak self] in self?.onRetry?() }
        let section: PreferencesSection?
        switch issue.category {
        case .authentication, .credentialStorage:
            section = .account
        case .storage:
            section = .libraryPrivacy
        default:
            section = nil
        }
        showState(symbol: "exclamationmark.triangle", title: issue.title, detail: issue.message,
                  primary: issue.recoveryTitle, primaryAction: primaryAction,
                  secondary: "Open Settings…", secondaryAction: { [weak self] in self?.onShowSettings?(section) })
    }

    private func showState(symbol: String, title: String, detail: String,
                           primary: String? = nil, primaryAction: (() -> Void)? = nil,
                           secondary: String? = nil, secondaryAction: (() -> Void)? = nil) {
        scrollView.isHidden = true
        stateStack.isHidden = false
        let config = NSImage.SymbolConfiguration(pointSize: 26, weight: .light)
        stateIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        stateTitleLabel.stringValue = title
        stateDetailLabel.stringValue = detail
        statePrimaryAction = primaryAction
        stateSecondaryAction = secondaryAction
        primaryStateButton.title = primary ?? ""
        primaryStateButton.isHidden = primary == nil
        secondaryStateButton.title = secondary ?? ""
        secondaryStateButton.isHidden = secondary == nil
        returnToCurrentButton.isHidden = true
    }

    private func showSyncedLyrics(_ lines: [LyricLine]) {
        scrollView.isHidden = false
        stateStack.isHidden = true
        let size = CGFloat(UISettings.shared.lyricFontSize)
        let alignment = UISettings.shared.lyricAlignment.appKitValue
        for line in lines {
            let row = LyricRowView(line: line, textSize: size, alignment: alignment)
            row.onActivate = { [weak self] lyricTime in
                guard let self, let engine = self.engine else { return }
                self.onSeek?(LyricsTiming.playbackPosition(forLyricAt: lyricTime,
                                                           effectiveOffsetMs: engine.effectiveOffsetMs,
                                                           durationMs: engine.nowPlaying?.durationMs))
            }
            lyricsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: lyricsStack.widthAnchor).isActive = true
            rows.append(row)
        }
        returnToCurrentButton.isHidden = isFollowingLyrics
    }

    private func showPlainLyrics(_ plain: String) {
        scrollView.isHidden = false
        stateStack.isHidden = true
        let label = NSTextField(wrappingLabelWithString: plain)
        label.font = .systemFont(ofSize: CGFloat(UISettings.shared.lyricFontSize))
        label.textColor = .labelColor
        label.alignment = UISettings.shared.lyricAlignment.appKitValue
        label.isSelectable = true
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.cell?.wraps = true
        label.cell?.usesSingleLineMode = false
        label.preferredMaxLayoutWidth = Self.standardContentSize.width - 36
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setAccessibilityLabel("Text-only lyrics")
        lyricsStack.addArrangedSubview(label)
        label.widthAnchor.constraint(equalTo: lyricsStack.widthAnchor, constant: -36).isActive = true
        returnToCurrentButton.isHidden = true
    }

    private func clearLyrics() {
        rows.removeAll()
        highlightedRowIndex = nil
        lyricsStack.arrangedSubviews.forEach {
            lyricsStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        lyricsStack.invalidateIntrinsicContentSize()
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

#if DEBUG
    /// Exercises the same replacement path as `reload()` without requiring a
    /// network-backed engine state in layout regression tests.
    func replaceSyncedLyricsForTesting(_ lines: [LyricLine]) {
        _ = view
        clearLyrics()
        showSyncedLyrics(lines)
    }

    var lyricsScrollViewForTesting: NSScrollView { scrollView }
    var lyricsRowsForTesting: [LyricRowView] { rows }
#endif

    func highlight(_ index: Int?) {
        guard isViewLoaded else { return }
        if highlightedRowIndex != index {
            if let old = highlightedRowIndex, rows.indices.contains(old) { rows[old].setActive(false) }
            if let index, rows.indices.contains(index) { rows[index].setActive(true) }
            highlightedRowIndex = index
        }
        guard isFollowingLyrics, let index, rows.indices.contains(index) else { return }
        scrollToLine(index)
    }

    private func scrollToLine(_ index: Int) {
        guard rows.indices.contains(index) else { return }
        view.layoutSubtreeIfNeeded()
        let row = rows[index]
        let visibleHeight = scrollView.contentView.bounds.height
        let target = row.frame.midY - visibleHeight / 2
        let maxY = max(0, lyricsStack.frame.height - visibleHeight)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: min(max(0, target), maxY)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func pauseFollowingForManualScroll() {
        guard !rows.isEmpty, isFollowingLyrics else { return }
        isFollowingLyrics = false
        returnToCurrentButton.isHidden = false
    }

    @objc private func userDidStartLiveScroll() {
        pauseFollowingForManualScroll()
    }

    @objc private func returnToCurrentTapped() {
        isFollowingLyrics = true
        returnToCurrentButton.isHidden = true
        if let index = highlightedRowIndex { scrollToLine(index) }
    }

    func applyAppearancePreferences() {
        guard isViewLoaded else { return }
        isFollowingLyrics = UISettings.shared.followLyrics
        reload()
    }

    func updateUpNext(_ upNext: UpNext?) {
        guard isViewLoaded else { return }
        if let upNext {
            upNextLabel.stringValue = "Up next · \(upNext.title) — \(upNext.artist)"
            upNextLabel.toolTip = upNextLabel.stringValue
            upNextLabel.setAccessibilityLabel(upNextLabel.stringValue)
            upNextRow.isHidden = false
        } else {
            upNextRow.isHidden = true
        }
    }

    private func setPreferredContentSize(_ size: NSSize) {
        if preferredContentSize != size { preferredContentSize = size }
        // Reassert the requested size even when the state stays in the standard
        // presentation. This repairs any window width AppKit may have derived
        // from stale descendant fitting sizes during a previous song.
        onPreferredContentSizeChange?(size)
    }

    private func showMatchPicker() {
        guard let engine else { return }
        matchPopover?.performClose(nil)
        let controller = MatchPickerController(candidates: engine.candidates,
                                               selectedIndex: engine.candidateIndex,
                                               canUndo: undoTrackId == engine.nowPlaying?.trackId)
        let picker = NSPopover()
        picker.behavior = .transient
        picker.contentViewController = controller
        controller.onSelect = { [weak self, weak picker] index in
            self?.onSelectMatch?(index)
            picker?.performClose(nil)
        }
        controller.onWrong = { [weak self, weak picker] in
            self?.rejectCurrentMatch()
            picker?.performClose(nil)
        }
        controller.onUndo = { [weak self, weak picker] in
            self?.undoWrongLyrics()
            picker?.performClose(nil)
        }
        controller.onReload = { [weak self, weak picker] in
            self?.onReloadLyrics?()
            picker?.performClose(nil)
        }
        controller.onSettings = { [weak self, weak picker] in
            picker?.performClose(nil)
            self?.onShowSettings?(.lyrics)
        }
        matchPopover = picker
        picker.show(relativeTo: fixLyricsButton.bounds, of: fixLyricsButton, preferredEdge: .maxY)
    }

    private func rejectCurrentMatch() {
        guard let trackId = engine?.nowPlaying?.trackId, let current = engine?.current else { return }
        guard onTrash?() == true else { return }
        undoTrackId = trackId
        undoFingerprint = current.fingerprint
        undoRow.isHidden = false
        undoButton.setAccessibilityLabel("Undo excluding the lyrics match")
        NSAccessibility.post(element: undoRow, notification: .layoutChanged)
        undoLabel.setAccessibilityValue("Lyrics match excluded. Undo is available.")
        NSAccessibility.post(element: undoLabel, notification: .valueChanged)
    }

    /// Keeps correction from the quick menu reversible in the popover too.
    func rejectCurrentMatchFromExternalAction() {
        guard isViewLoaded else { return }
        rejectCurrentMatch()
    }

    private func undoWrongLyrics() {
        guard let trackId = undoTrackId,
              trackId == engine?.nowPlaying?.trackId,
              let fingerprint = undoFingerprint else { return }
        guard onUndoWrongLyrics?(trackId, fingerprint) == true else { return }
        hideUndo()
    }

    private func hideUndo() {
        undoTrackId = nil
        undoFingerprint = nil
        undoRow.isHidden = true
    }

    private func loadArtwork(_ urlString: String?) {
        guard let urlString else {
            artworkTask?.cancel()
            artworkTask = nil
            artwork.image = Self.placeholder
            artURLLoaded = nil
            return
        }
        guard urlString != artURLLoaded else { return }
        artworkTask?.cancel()
        artURLLoaded = urlString
        artwork.image = Self.placeholder
        guard let url = URL(string: urlString) else { return }
        artworkTask = AppNetwork.session.dataTask(with: url) { [weak self] data, _, _ in
            guard let data, let image = NSImage(data: data) else { return }
            DispatchQueue.main.async {
                guard let self, self.artURLLoaded == urlString else { return }
                self.artworkTask = nil
                self.artwork.image = image
            }
        }
        artworkTask?.resume()
    }

    private func showCopyLinkFeedback() {
        copyFeedbackTimer?.invalidate()
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        copyLinkButton.image = NSImage(systemSymbolName: "checkmark",
                                       accessibilityDescription: "Song link copied")?
            .withSymbolConfiguration(config)
        copyLinkButton.contentTintColor = AppAccentColor.current
        copyLinkButton.toolTip = "Song link copied"
        copyLinkButton.setAccessibilityLabel("Song link copied")
        NSAccessibility.post(element: copyLinkButton, notification: .titleChanged)
        copyFeedbackTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.resetCopyLinkButton() }
        }
    }

    private func resetCopyLinkButton() {
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        copyLinkButton.image = NSImage(systemSymbolName: "link",
                                       accessibilityDescription: "Copy Spotify Song Link")?
            .withSymbolConfiguration(config)
        copyLinkButton.contentTintColor = nil
        copyLinkButton.toolTip = "Copy Spotify Song Link"
        copyLinkButton.setAccessibilityLabel("Copy Spotify Song Link")
        copyFeedbackTimer = nil
    }

    @objc private func primaryStateTapped() { statePrimaryAction?() }
    @objc private func secondaryStateTapped() { stateSecondaryAction?() }
    @objc private func retryTapped() {
        let issue: UserFacingIssue?
        switch engine?.state {
        case .stale(_, let value), .failed(let value): issue = value
        default: issue = nil
        }
        if issue?.category == .authentication {
            onLogin?()
        } else {
            onRetry?()
        }
    }
    @objc private func fixLyricsTapped() { showMatchPicker() }
    @objc private func deviceTapped() { onShowDevices?(deviceButton) }
    @objc private func settingsTapped() { onShowSettings?(nil) }
    @objc private func prevTapped() { onPrevious?() }
    @objc private func playPauseTapped() { onPlayPause?() }
    @objc private func nextTrackTapped() { onNext?() }
    @objc private func undoWrongLyricsTapped() { undoWrongLyrics() }
    @objc private func copyLinkTapped() {
        if onCopySongLink?() == true { showCopyLinkFeedback() }
    }
}
