import AppKit

/// A row in a sheet: picture or symbol, one or two lines, optional checkmark.
private final class SheetRowView: NSButton {
    private let picture = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let check = NSImageView()
    private var hovering = false
    private let onSelect: (() -> Void)?
    private var artworkTask: Task<Void, Never>?

    init(width: CGFloat, height: CGFloat, title: String, detail: String?, symbol: String?,
         artworkURL: String?, checked: Bool, accent: NSColor, onSelect: (() -> Void)?) {
        self.onSelect = onSelect
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: height))
        self.title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        focusRingType = .exterior
        target = self
        action = #selector(selected)
        refusesFirstResponder = onSelect == nil
        wantsLayer = true
        layer?.cornerRadius = 8

        let side: CGFloat = artworkURL != nil || symbol == nil ? 36 : 22
        picture.frame = NSRect(x: 8, y: (height - side) / 2, width: side, height: side)
        picture.wantsLayer = true
        if let symbol {
            picture.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
            picture.contentTintColor = PlayerTheme.ink
            picture.imageScaling = .scaleNone
        } else {
            picture.layer?.cornerRadius = 5
            picture.layer?.masksToBounds = true
            picture.imageScaling = .scaleProportionallyUpOrDown
            picture.layer?.backgroundColor = resolved(PlayerTheme.fill)
        }
        addSubview(picture)

        let x = picture.frame.maxX + 10
        let textWidth = width - x - (checked ? 34 : 10)
        nameLabel.stringValue = title
        nameLabel.font = .systemFont(ofSize: 13, weight: detail != nil || checked ? .semibold : .regular)
        nameLabel.textColor = PlayerTheme.ink
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.frame = NSRect(x: x, y: detail == nil ? (height - 17) / 2 : height / 2 - 17,
                                 width: textWidth, height: 17)
        addSubview(nameLabel)
        if let detail {
            detailLabel.stringValue = detail
            detailLabel.font = .systemFont(ofSize: 12)
            detailLabel.textColor = PlayerTheme.secondaryInk
            detailLabel.lineBreakMode = .byTruncatingTail
            detailLabel.frame = NSRect(x: x, y: height / 2 + 1, width: textWidth, height: 16)
            addSubview(detailLabel)
        }
        if checked {
            check.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .bold))
            check.contentTintColor = accent
            check.frame = NSRect(x: width - 30, y: (height - 20) / 2, width: 20, height: 20)
            addSubview(check)
        }
        for view in [picture, nameLabel, detailLabel, check] { view.setAccessibilityElement(false) }
        setAccessibilityLabel([title, detail, checked ? "current device" : nil]
            .compactMap { $0 }.joined(separator: ", "))
        setAccessibilityRole(onSelect == nil ? .staticText : .button)

        if symbol == nil, let artworkURL {
            if let artwork = ArtworkLoader.shared.cached(artworkURL) {
                picture.image = artwork.image
            } else {
                artworkTask = Task { [weak self] in
                    guard let artwork = await ArtworkLoader.shared.load(artworkURL),
                          let self, !Task.isCancelled else { return }
                    self.picture.image = artwork.image
                    PlayerTheme.enter(self.picture, offset: .zero, duration: 0.25)
                }
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { artworkTask?.cancel() }
    override var isFlipped: Bool { true }

    @objc private func selected() { onSelect?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways],
                                       owner: self))
    }
    override func mouseEntered(with event: NSEvent) { setHovering(true) }
    override func mouseExited(with event: NSEvent) { setHovering(false) }
    private func setHovering(_ value: Bool) {
        guard onSelect != nil else { return }
        layer?.backgroundColor = value ? resolved(PlayerTheme.fill) : nil
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }
}

/// The card that rises over the lyrics with the queue or the devices.
final class PlayerSheetView: FlippedView {
    private let heading = NSTextField(labelWithString: "")
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private let scrollView = NSScrollView()
    private let list = FlippedView()
    private let volumeIcon = NSImageView()
    let volume = BarSlider()
    private var rows: [NSView] = []
    private var contentKey = ""
    private var showsVolume = false

    init(title: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        heading.stringValue = title
        heading.font = .systemFont(ofSize: 12, weight: .semibold)
        heading.textColor = PlayerTheme.secondaryInk
        addSubview(heading)
        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = PlayerTheme.secondaryInk
        addSubview(emptyLabel)
        scrollView.contentView = VerticalOnlyClipView()
        scrollView.documentView = list
        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = false
        list.wantsLayer = true
        addSubview(scrollView)
        volumeIcon.image = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        volumeIcon.contentTintColor = PlayerTheme.secondaryInk
        volumeIcon.setAccessibilityElement(false)
        volume.setAccessibilityLabel("Volume")
        addSubview(volumeIcon)
        addSubview(volume)
        setVolume(nil)
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func updateColors() { layer?.backgroundColor = resolved(PlayerTheme.card) }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func layout() {
        super.layout()
        heading.frame = NSRect(x: 18, y: 14, width: bounds.width - 36, height: 16)
        emptyLabel.frame = NSRect(x: 18, y: 40, width: bounds.width - 36, height: 54)
        let bottom: CGFloat = showsVolume ? 48 : 0
        scrollView.frame = NSRect(x: 0, y: 36, width: bounds.width,
                                  height: max(0, bounds.height - 36 - bottom))
        volumeIcon.frame = NSRect(x: 16, y: bounds.height - 37, width: 22, height: 18)
        volume.frame = NSRect(x: 46, y: bounds.height - 36, width: bounds.width - 64, height: 16)
        layoutRows()
    }

    private func layoutRows() {
        var y: CGFloat = 0
        for row in rows {
            row.setFrameOrigin(NSPoint(x: 10, y: y))
            y += row.frame.height
        }
        list.frame = NSRect(x: 0, y: 0, width: bounds.width,
                            height: max(scrollView.frame.height, y + 8))
    }

    private func replaceRows(_ newRows: [NSView], key: String, empty: String) {
        contentKey = key
        rows.forEach { $0.removeFromSuperview() }
        rows = newRows
        rows.forEach(list.addSubview)
        emptyLabel.stringValue = empty
        emptyLabel.isHidden = !newRows.isEmpty
        layoutRows()
    }

    func showQueue(_ tracks: [SpotifyClient.QueuedTrack], accent: NSColor) {
        let key = "queue|" + tracks.map(\.id).joined(separator: ",")
        guard key != contentKey else { return }
        replaceRows(tracks.map {
            SheetRowView(width: bounds.width - 20, height: 48, title: $0.query.title,
                         detail: $0.query.artist, symbol: nil, artworkURL: $0.artworkURL,
                         checked: false, accent: accent, onSelect: nil)
        }, key: key, empty: "Nothing is queued after this song.")
    }

    /// `devices` is nil while the list is loading.
    func showDevices(_ devices: [SpotifyClient.Device]?, accent: NSColor,
                     onSelect: @escaping (String) -> Void) {
        guard let devices else {
            replaceRows([], key: "loading", empty: "Looking for devices…")
            return
        }
        let key = "devices|" + devices.map { "\($0.id)\($0.isActive)" }.joined(separator: ",")
        guard key != contentKey else { return }
        replaceRows(devices.map { device in
            SheetRowView(width: bounds.width - 20, height: 40, title: device.name, detail: nil,
                         symbol: device.symbolName, artworkURL: nil, checked: device.isActive,
                         accent: accent, onSelect: { onSelect(device.id) })
        }, key: key, empty: "No devices found. Open Spotify on a device to see it here.")
    }

    /// Hides the volume row for devices that cannot be controlled.
    func setVolume(_ percent: Int?) {
        let shown = percent != nil
        if shown != showsVolume {
            showsVolume = shown
            needsLayout = true
        }
        volume.isHidden = !shown
        volumeIcon.isHidden = !shown
        if let percent {
            volume.update(fraction: Double(percent) / 100)
            volume.setAccessibilityValueDescription("\(percent) percent")
        }
    }

    /// Rows follow the card up one after another.
    func enterRows() {
        for (index, row) in rows.prefix(10).enumerated() {
            PlayerTheme.enter(row, offset: CGSize(width: 0, height: 26), duration: 0.5,
                              delay: 0.04 + Double(index) * 0.035)
        }
    }
}
