import AppKit

/// Where a line is within its display time, for pacing the panning.
struct StatusLineTiming: Equatable {
    var elapsed: TimeInterval
    var duration: TimeInterval
    var isPlaying: Bool

    /// Hold the start long enough to read, and arrive before the line ends.
    var panStart: TimeInterval { min(0.75, max(0.2, duration * 0.18)) }
    var panEnd: TimeInterval { max(panStart + 0.05, duration - min(0.45, max(0.15, duration * 0.12))) }
    /// Fraction of the way across at `elapsed`.
    var progress: Double { max(0, min(1, (elapsed - panStart) / (panEnd - panStart))) }
}

/// Draws one line of menu bar text in full. AppKit only asks a view to draw what
/// is visible when it is laid out, which leaves gaps once the layer is panned, so
/// this renders the whole line into the layer itself.
final class StatusTextView: NSView {
    private var string = NSAttributedString()
    var text = "" {
        didSet {
            string = NSAttributedString(string: text, attributes: [
                .font: NSFont.menuBarFont(ofSize: 0), .foregroundColor: NSColor.labelColor,
            ])
            needsDisplay = true
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Rounded up, so the last glyph is never shaved off.
    var textSize: NSSize {
        let size = string.size()
        return NSSize(width: ceil(size.width) + 1, height: ceil(size.height))
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let string = string
        guard string.length > 0, bounds.width > 0 else { layer?.contents = nil; return }
        // `labelColor` resolves against the menu bar's appearance here.
        let image = NSImage(size: bounds.size, flipped: false) { _ in
            string.draw(at: .zero)
            return true
        }
        let scale = window?.backingScaleFactor ?? 2
        layer?.contentsScale = scale
        layer?.contents = image.layerContents(forContentsScale: scale)
    }

    /// A display request made while the view is still empty is dropped.
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// The lyric in the menu bar: centered when it fits, otherwise softly faded at
/// the edges and panned across while the line is sung.
final class StatusLineView: NSView {
    private static let endPadding: CGFloat = 10
    private static let fadeWidth: CGFloat = 16

    private let edgeFade = CAGradientLayer()
    private var label = StatusTextView()
    private var overflow: CGFloat = 0
    private(set) var text = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        edgeFade.startPoint = CGPoint(x: 0, y: 0.5)
        edgeFade.endPoint = CGPoint(x: 1, y: 0.5)
        addSubview(label)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Clicks belong to the status button.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var isOverflowing: Bool { overflow > 0 }
    var labelFrameForTesting: NSRect { label.frame }

    /// - Parameter timing: nil keeps a long line still.
    func show(_ newText: String, timing: StatusLineTiming?, dimmed: Bool, animated: Bool) {
        let changed = newText != text || (timing?.elapsed ?? 1) < 0.4
        text = newText
        if animated, changed, !label.text.isEmpty { replaceLabel() }
        if label.text != newText { label.text = newText }
        label.alphaValue = dimmed ? 0.55 : 1
        layoutLabel(timing: timing)
        if animated, changed {
            PlayerTheme.enter(label, offset: CGSize(width: 0, height: upwards(-8)), duration: 0.32, delay: 0.07)
        }
    }

    /// Lays the current line out for the view's size, e.g. during a resize.
    func layoutLabel(timing: StatusLineTiming?) {
        let size = label.textSize
        let width = size.width
        overflow = width > bounds.width ? width - bounds.width + Self.endPadding : 0
        label.layer?.removeAnimation(forKey: "pan")
        edgeFade.removeAllAnimations()

        let y = floor((bounds.height - size.height) / 2)
        guard overflow > 0 else {
            label.frame = NSRect(x: floor((bounds.width - width) / 2), y: y, width: width, height: size.height)
            layer?.mask = nil
            return
        }
        let progress = timing?.progress ?? 0
        let isPanning = timing?.isPlaying == true && progress < 1
        let target = isPanning ? 1 : progress
        label.frame = NSRect(x: -overflow * CGFloat(target), y: y, width: width, height: size.height)

        let leading = NSNumber(value: Double(min(0.3, Self.fadeWidth / max(1, bounds.width))))
        withoutLayerAnimations {
            edgeFade.frame = bounds
            edgeFade.locations = [0, leading, NSNumber(value: 1 - leading.doubleValue), 1]
            edgeFade.colors = Self.fadeColors(leading: target > 0, trailing: target < 1)
            layer?.mask = edgeFade
        }
        guard isPanning, let timing, let labelLayer = label.layer else { return }
        let now = CACurrentMediaTime()
        let delay = max(0, timing.panStart - timing.elapsed)
        let duration = max(0.05, timing.panEnd - max(timing.elapsed, timing.panStart))
        // The frame already sits at the end; the animation covers the way there.
        let pan = CABasicAnimation(keyPath: "transform.translation.x")
        pan.fromValue = overflow * CGFloat(1 - progress)
        pan.toValue = 0
        pan.beginTime = labelLayer.convertTime(now, from: nil) + delay
        pan.duration = duration
        pan.fillMode = .backwards
        labelLayer.add(pan, forKey: "pan")

        let fade = CAKeyframeAnimation(keyPath: "colors")
        fade.values = [Self.fadeColors(leading: progress > 0, trailing: true),
                       Self.fadeColors(leading: true, trailing: true),
                       Self.fadeColors(leading: true, trailing: true),
                       Self.fadeColors(leading: true, trailing: false)]
        fade.keyTimes = [0, 0.08, 0.92, 1]
        fade.beginTime = edgeFade.convertTime(now, from: nil) + delay
        fade.duration = duration
        fade.fillMode = .backwards
        edgeFade.add(fade, forKey: "fade")
    }

    private static func fadeColors(leading: Bool, trailing: Bool) -> [CGColor] {
        [leading ? .clear : .black, .black, .black, trailing ? .clear : .black]
            .map { (color: NSColor) in color.cgColor }
    }

    private func upwards(_ distance: CGFloat) -> CGFloat {
        layer?.contentsAreFlipped() == true ? -distance : distance
    }

    private func replaceLabel() {
        let old = label
        label = StatusTextView()
        addSubview(label)
        guard !PlayerTheme.reduceMotion, let layer = old.layer else { return old.removeFromSuperview() }
        let rise = CABasicAnimation(keyPath: "transform.translation.y")
        rise.byValue = upwards(8)
        rise.duration = 0.2
        layer.add(rise, forKey: "leave")
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.18
            old.animator().alphaValue = 0
        }, completionHandler: { MainActor.assumeIsolated { old.removeFromSuperview() } })
    }
}

/// The left edge of the menu bar item. Dragging it resizes the item live.
final class StatusResizeGrip: NSView {
    static let width: CGFloat = 9
    /// The width that puts the left edge at `pointer`.
    static func width(pointer: CGFloat, itemMaxX: CGFloat, grabOffset: CGFloat,
                      room: CGFloat?) -> CGFloat {
        let range = Settings.widthRange
        let wanted = min(max(itemMaxX - pointer + grabOffset, range.lowerBound), range.upperBound)
        return StatusItemFit.clamp(wanted, to: room).rounded()
    }

    /// The new width while dragging; `finished` is true once, at the end.
    var onResize: ((_ pointerX: CGFloat, _ grabOffset: CGFloat, _ finished: Bool) -> Void)?
    private(set) var isDragging = false
    private let handle = CALayer()
    private var dragTimer: Timer?
    private var grabOffset: CGFloat = 0
    private var startX: CGFloat = 0
    /// A click without movement must not count as choosing a width.
    private var hasMoved = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        handle.cornerRadius = 1.5
        handle.opacity = 0
        layer?.addSublayer(handle)
        toolTip = "Drag to resize"
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        withoutLayerAnimations {
            handle.frame = CGRect(x: 3, y: (bounds.height - 12) / 2, width: 3, height: 12)
        }
    }

    private func showHandle(_ shown: Bool) {
        handle.backgroundColor = resolved(.labelColor)
        handle.opacity = shown ? 0.7 : 0
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .cursorUpdate, .activeAlways], owner: self))
    }
    override func cursorUpdate(with event: NSEvent) { NSCursor.resizeLeftRight.set() }
    override func mouseEntered(with event: NSEvent) { showHandle(true); NSCursor.resizeLeftRight.set() }
    override func mouseExited(with event: NSEvent) {
        guard !isDragging else { return }
        showHandle(false)
        NSCursor.arrow.set()
    }

    /// The item moves under the pointer while it resizes, which makes dragged
    /// events unreliable. Following the pointer itself is not affected.
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        isDragging = true
        startX = NSEvent.mouseLocation.x
        hasMoved = false
        grabOffset = NSEvent.mouseLocation.x - window.convertToScreen(convert(bounds, to: nil)).minX
        showHandle(true)
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.followPointer() }
        }
        RunLoop.main.add(timer, forMode: .common)
        dragTimer = timer
    }

    private func followPointer() {
        let finished = NSEvent.pressedMouseButtons & 1 == 0
        if finished {
            dragTimer?.invalidate()
            dragTimer = nil
            isDragging = false
            showHandle(false)
            NSCursor.arrow.set()
        }
        let pointer = NSEvent.mouseLocation.x
        if abs(pointer - startX) >= 2 { hasMoved = true }
        if hasMoved { onResize?(pointer, grabOffset, finished) }
    }

    override func mouseUp(with event: NSEvent) {}
}
