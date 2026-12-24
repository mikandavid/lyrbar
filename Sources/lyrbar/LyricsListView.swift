import AppKit

/// Lays out and draws one lyric. Measuring, drawing and the fill all use the
/// same text layout, so they can never disagree about where a line wraps.
final class LyricTextView: NSView {
    private let storage: NSTextStorage
    private let manager = NSLayoutManager()
    private let container = NSTextContainer(size: .zero)

    init(text: String, size: CGFloat, alignment: NSTextAlignment) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byWordWrapping
        storage = NSTextStorage(string: text, attributes: [
            .font: PlayerTheme.voiceFont(size: size, for: text),
            .foregroundColor: PlayerTheme.ink,
            .paragraphStyle: paragraph,
            .kern: -size * 0.012,
        ])
        super.init(frame: .zero)
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    func height(forWidth width: CGFloat) -> CGFloat {
        container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        manager.ensureLayout(for: container)
        return ceil(manager.usedRect(for: container).height)
    }

    /// The box around the text of every wrapped line, top to bottom.
    func lineBoxes() -> [NSRect] {
        var boxes: [NSRect] = []
        manager.ensureLayout(for: container)
        manager.enumerateLineFragments(
            forGlyphRange: manager.glyphRange(for: container)
        ) { _, used, _, _, _ in boxes.append(used) }
        return boxes
    }

    override func draw(_ dirtyRect: NSRect) {
        manager.drawGlyphs(forGlyphRange: manager.glyphRange(for: container), at: .zero)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// How far the current line has been sung. Lyrics are timed per line, so
/// progress inside a line is an estimate.
struct LyricFill: Equatable {
    /// Below zero, the line waits before it starts to fill.
    var progress: Double
    /// Time for the whole line, not what is left of it.
    var duration: TimeInterval
    var isPlaying: Bool

    /// Singing usually ends before the next line starts, and a line followed by
    /// an instrumental break must not crawl along until the break is over.
    static func singingDuration(windowMs: Int, characters: Int) -> TimeInterval {
        let window = Double(max(1, windowMs)) / 1000
        return max(0.2, min(window * 0.88, max(1.6, Double(characters) * 0.13)))
    }
}

/// A lyric line is a real button so Full Keyboard Access and VoiceOver users can
/// seek with the same control as pointer users.
final class LyricRowView: NSButton {
    static let verticalInset: CGFloat = 8

    let timeMs: Int
    let lyricText: String
    var onActivate: ((Int) -> Void)?

    private let textView: LyricTextView
    private let fillView: LyricTextView
    private let fillMask = CALayer()
    private let isRightToLeft: Bool
    /// Sings along in place of the note while a break in the lyrics lasts.
    private let bird: LyrebirdView?
    private let textAlignment: NSTextAlignment
    private var restingOpacity: CGFloat = 0.4
    private var hovering = false
    private(set) var isCurrent = false

    init(line: LyricLine, textSize: CGFloat, alignment: NSTextAlignment) {
        timeMs = line.timeMs
        // Some providers mark a break with an empty line, others with a note.
        let isBreak = !line.text.unicodeScalars.contains { $0.properties.isAlphabetic || $0.properties.numericType != nil }
        lyricText = isBreak ? "♪" : line.text
        textView = LyricTextView(text: lyricText, size: textSize, alignment: alignment)
        fillView = LyricTextView(text: lyricText, size: textSize, alignment: alignment)
        textAlignment = alignment
        bird = isBreak ? LyrebirdView(frame: .zero) : nil
        isRightToLeft = lyricText.unicodeScalars.first(where: { $0.properties.isAlphabetic })
            .map { (0x0590...0x08FF).contains($0.value) } ?? false
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        focusRingType = .exterior
        target = self
        action = #selector(activateLine)
        wantsLayer = true
        layer?.masksToBounds = false
        addSubview(textView)
        addSubview(fillView)
        fillView.layer?.mask = fillMask
        fillView.isHidden = true
        if let bird {
            bird.isInteractive = false
            bird.facesRight = alignment != .right
            bird.isHidden = true
            addSubview(bird)
        }
        setAccessibilityLabel(isBreak ? "Instrumental break" : lyricText)
        setAccessibilityHelp("Seek playback to \(playbackTimeDescription(timeMs)).")
        setAccessibilityIdentifier("lyric-line-\(timeMs)")
        updateAccessibilityValue()
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    /// Sizes the row for `width` and returns its height.
    func fit(width: CGFloat) -> CGFloat {
        let height = textView.height(forWidth: width)
        _ = fillView.height(forWidth: width)
        let frame = NSRect(x: 0, y: Self.verticalInset, width: width, height: height)
        textView.frame = frame
        fillView.frame = frame
        textView.needsDisplay = true
        fillView.needsDisplay = true
        if let bird {
            let size = LyrebirdArt.bounds.size
            let birdWidth = height * size.width / size.height
            let x = textAlignment == .right ? width - birdWidth : textAlignment == .center ? (width - birdWidth) / 2 : 0
            bird.frame = NSRect(x: x, y: Self.verticalInset, width: birdWidth, height: height)
        }
        return height + Self.verticalInset * 2
    }

    // MARK: Emphasis

    func setCurrent(_ current: Bool, distance: Int, browsing: Bool, animated: Bool) {
        let becameCurrent = current != isCurrent
        isCurrent = current
        if PlayerTheme.increaseContrast {
            restingOpacity = 0.75
        } else if browsing {
            restingOpacity = 0.62
        } else {
            restingOpacity = 0.50 - 0.06 * CGFloat(min(5, max(0, distance - 1)))
        }
        if becameCurrent {
            setAccessibilitySelected(current)
            if let bird {
                bird.isHidden = !current
                if current, animated { PlayerTheme.enter(bird, offset: CGSize(width: 0, height: 10)) }
            }
            updateAccessibilityValue()
            if !current {
                fillView.isHidden = true
                fillMask.sublayers = nil
            }
        }
        updateOpacity(duration: animated ? 0.45 : 0)
    }

    private func updateOpacity(duration: TimeInterval) {
        // While the fill runs, the text underneath is the part not yet sung.
        let opacity: CGFloat = isCurrent && bird != nil ? 0
            : isCurrent ? (fillView.isHidden ? 1 : 0.6)
            : (hovering ? 0.85 : restingOpacity)
        guard textView.alphaValue != opacity else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = PlayerTheme.easeOut
            textView.animator().alphaValue = opacity
        }
    }

    /// Color of the surface, which shows through the bird's eye.
    var ground: NSColor = .windowBackgroundColor { didSet { bird?.ground = ground } }

    func setFill(_ fill: LyricFill?) {
        if let bird {
            bird.setMood(fill?.isPlaying == true ? .singing : .idle)
            return
        }
        guard isCurrent, let fill, !PlayerTheme.reduceMotion else {
            fillView.isHidden = true
            fillMask.sublayers = nil
            updateOpacity(duration: 0.2)
            return
        }
        fillView.isHidden = false
        updateOpacity(duration: 0.2)

        let boxes = textView.lineBoxes()
        let total = boxes.reduce(0) { $0 + $1.width }
        guard total > 0 else { return }
        let feather: CGFloat = 26
        withoutLayerAnimations {
            fillMask.frame = fillView.bounds
            fillMask.sublayers = nil
            var start = 0.0
            for box in boxes where box.width > 0 {
                let end = start + box.width / total
                let sweep = CAGradientLayer()
                let edge = NSNumber(value: Double(box.width / (box.width + feather)))
                sweep.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
                sweep.locations = [0, edge, 1]
                sweep.startPoint = CGPoint(x: isRightToLeft ? 1 : 0, y: 0.5)
                sweep.endPoint = CGPoint(x: isRightToLeft ? 0 : 1, y: 0.5)
                sweep.anchorPoint = .zero
                sweep.bounds = CGRect(x: 0, y: 0, width: box.width + feather, height: box.height)
                let finished = isRightToLeft ? box.minX - feather : box.minX
                let distance = (box.width + feather) * (isRightToLeft ? 1 : -1)
                func x(_ local: Double) -> CGFloat {
                    finished + distance * CGFloat(1 - max(0, min(1, local)))
                }
                let local = (fill.progress - start) / (end - start)
                sweep.position = CGPoint(x: x(fill.isPlaying ? 1 : local), y: box.minY)
                fillMask.addSublayer(sweep)
                if fill.isPlaying, local < 1 {
                    let run = CABasicAnimation(keyPath: "position.x")
                    run.fromValue = x(local)
                    run.toValue = x(1)
                    run.beginTime = sweep.convertTime(CACurrentMediaTime(), from: nil)
                        + max(0, start - fill.progress) * fill.duration
                    run.duration = max(0.01, (end - max(start, fill.progress)) * fill.duration)
                    run.fillMode = .both
                    sweep.add(run, forKey: "sweep")
                }
                start = end
            }
        }
    }

    private func updateAccessibilityValue() {
        let time = playbackTimeDescription(timeMs)
        setAccessibilityValue(isCurrent ? "Current lyric at \(time)" : "Lyric at \(time)")
    }

    // MARK: Interaction

    @objc private func activateLine() { onActivate?(timeMs) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways],
                                       owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; updateOpacity(duration: 0.15) }
    override func mouseExited(with event: NSEvent) { hovering = false; updateOpacity(duration: 0.3) }

    /// The text must not intercept pointer events intended for the button.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }
}

/// Keeps trackpad momentum and elastic scrolling from moving content sideways.
final class VerticalOnlyClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var constrained = super.constrainBoundsRect(proposedBounds)
        constrained.origin.x = documentView?.frame.minX ?? 0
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

/// The scrolling lyrics. Following a line jumps the scroll position and lets
/// every row spring over from where it was, each a moment after the one above,
/// so scrolling, hit testing and accessibility always use the real position.
final class LyricsListView: FlippedView {
    /// Where the current line sits, as a fraction of the visible height.
    /// Earlier lines sit above it, so a song starts at the very top.
    private static let anchor: CGFloat = 0.38
    private static let topInset: CGFloat = 8
    private static let resumeDelay: TimeInterval = 2.5

    var onSeek: ((Int) -> Void)?
    var followsAutomatically = true { didSet { if followsAutomatically, !oldValue { resumeFollowing() } } }

    let scrollView: NSScrollView = LyricsScrollView()
    private(set) var rows: [LyricRowView] = []
    private(set) var currentIndex: Int?
    private(set) var isBrowsing = false
    private let document = FlippedView()
    private let edgeFade = CAGradientLayer()
    private var plainLabel: NSTextField?
    private var resumeTimer: Timer?
    var ground: NSColor = .windowBackgroundColor { didSet { rows.forEach { $0.ground = ground } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.mask = edgeFade
        edgeFade.startPoint = CGPoint(x: 0.5, y: 0)
        edgeFade.endPoint = CGPoint(x: 0.5, y: 1)
        scrollView.contentView = VerticalOnlyClipView()
        scrollView.documentView = document
        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.horizontalScrollElasticity = .none
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.setAccessibilityLabel("Lyrics")
        document.wantsLayer = true
        addSubview(scrollView)
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(didScroll),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        (scrollView as? LyricsScrollView)?.onUserScroll = { [weak self] in self?.userDidScroll() }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        withoutLayerAnimations {
            edgeFade.frame = bounds
            edgeFade.locations = [0, 0.14, 0.8, 1]
        }
        updateEdgeFade(animated: false)
        layoutRows()
    }

    @objc private func didScroll() { updateEdgeFade(animated: window?.isVisible == true) }

    private var fadesTop: Bool?

    /// Text only fades at the top once there is something above it.
    private func updateEdgeFade(animated: Bool) {
        let fades = scrollView.contentView.bounds.minY > 4
        guard fades != fadesTop else { return }
        fadesTop = fades
        let top: NSColor = fades ? .clear : .black
        let colors = [top, .black, .black, .clear].map(\.cgColor)
        if animated, !PlayerTheme.reduceMotion {
            let fade = CABasicAnimation(keyPath: "colors")
            fade.fromValue = edgeFade.presentation()?.colors ?? edgeFade.colors
            fade.toValue = colors
            fade.duration = 0.3
            edgeFade.add(fade, forKey: "colors")
        }
        withoutLayerAnimations { edgeFade.colors = colors }
    }

    // MARK: Content

    func clear() {
        rows.forEach { $0.removeFromSuperview() }
        rows = []
        plainLabel?.removeFromSuperview()
        plainLabel = nil
        currentIndex = nil
        endBrowsing()
        layoutRows()
        scroll(toY: 0)
    }

    func showSynced(_ lines: [LyricLine], textSize: CGFloat, alignment: NSTextAlignment) {
        clear()
        rows = lines.map { line in
            let row = LyricRowView(line: line, textSize: textSize, alignment: alignment)
            row.onActivate = { [weak self] time in
                self?.resumeFollowing()
                self?.onSeek?(time)
            }
            row.ground = ground
            document.addSubview(row)
            return row
        }
        layoutRows()
        applyEmphasis(animated: false)
        scroll(toY: offset(for: 0))
    }

    func showPlain(_ text: String, textSize: CGFloat, alignment: NSTextAlignment) {
        clear()
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = PlayerTheme.voiceFont(size: max(14, textSize * 0.72), weight: 500, for: text)
        label.textColor = PlayerTheme.ink
        label.alignment = alignment
        label.isSelectable = true
        label.setAccessibilityLabel("Text-only lyrics")
        document.addSubview(label)
        plainLabel = label
        layoutRows()
        scroll(toY: 0)
    }

    private func layoutRows() {
        let width = max(1, bounds.width - PlayerTheme.margin * 2 - 4)
        let x = PlayerTheme.margin
        if let plainLabel {
            let height = ceil(plainLabel.sizeThatFits(
                NSSize(width: width, height: .greatestFiniteMagnitude)).height)
            plainLabel.frame = NSRect(x: x, y: Self.topInset, width: width, height: height)
            document.frame = NSRect(x: 0, y: 0, width: bounds.width,
                                    height: max(bounds.height, Self.topInset + height + bounds.height * 0.2))
            return
        }
        // Room below lets the last line reach the anchor. There is none above.
        var y = rows.isEmpty ? 0 : Self.topInset
        for row in rows {
            let height = row.fit(width: width)
            row.frame = NSRect(x: x, y: y, width: width, height: height)
            y += height
        }
        document.frame = NSRect(x: 0, y: 0, width: bounds.width,
                                height: rows.isEmpty ? bounds.height
                                    : y + bounds.height * (1 - Self.anchor))
    }

    // MARK: Following

    func setCurrent(_ index: Int?, animated: Bool) {
        guard index != currentIndex else { return }
        currentIndex = index
        applyEmphasis(animated: animated)
        if !isBrowsing, followsAutomatically { follow(animated: animated) }
    }

    func setFill(_ fill: LyricFill?) {
        guard let currentIndex, rows.indices.contains(currentIndex) else { return }
        rows[currentIndex].setFill(fill)
    }

    private func applyEmphasis(animated: Bool) {
        for (index, row) in rows.enumerated() {
            row.setCurrent(index == currentIndex, distance: abs(index - (currentIndex ?? 0)),
                           browsing: isBrowsing, animated: animated)
        }
    }

    private func offset(for index: Int) -> CGFloat {
        guard rows.indices.contains(index) else { return 0 }
        let target = rows[index].frame.midY - bounds.height * Self.anchor
        return max(0, min(target, document.frame.height - bounds.height))
    }

    private func scroll(toY y: CGFloat) {
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func follow(animated: Bool) {
        let index = currentIndex ?? 0
        guard rows.indices.contains(index) else { return }
        let before = scrollView.contentView.bounds
        let target = offset(for: index)
        scroll(toY: target)
        var travel = target - before.minY
        guard animated, abs(travel) > 0.5, !PlayerTheme.reduceMotion,
              window?.isVisible == true else { return }
        let reach = before.union(scrollView.contentView.bounds)
        // A long seek should glide in, not fly across the whole song.
        travel = max(-bounds.height * 0.6, min(bounds.height * 0.6, travel))
        for (position, row) in rows.enumerated() where row.frame.intersects(reach) {
            guard let layer = row.layer else { continue }
            let glide = PlayerTheme.spring("transform.translation.y", stiffness: 130, damping: 21)
            glide.fromValue = travel
            glide.toValue = 0
            glide.isAdditive = true
            glide.fillMode = .backwards
            glide.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil)
                + Double(max(0, min(9, position - index + 1))) * 0.036
            layer.add(glide, forKey: nil)
        }
    }

    /// Slides fresh lyrics in from the side the user skipped towards.
    func enter(direction: CGFloat) {
        PlayerTheme.enter(scrollView, offset: CGSize(width: 36 * direction, height: 0), duration: 0.52)
    }

    // MARK: Browsing

    private func userDidScroll() {
        guard !rows.isEmpty else { return }
        resumeTimer?.invalidate()
        if !isBrowsing {
            isBrowsing = true
            applyEmphasis(animated: true)
        }
        guard followsAutomatically else { return }
        let timer = Timer(timeInterval: Self.resumeDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.resumeFollowing() }
        }
        RunLoop.main.add(timer, forMode: .common)
        resumeTimer = timer
    }

    func resumeFollowing() {
        endBrowsing()
        guard !rows.isEmpty else { return }
        applyEmphasis(animated: true)
        follow(animated: true)
    }

    private func endBrowsing() {
        resumeTimer?.invalidate()
        resumeTimer = nil
        isBrowsing = false
    }
}
