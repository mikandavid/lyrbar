import AppKit

func playbackTimeDescription(_ milliseconds: Int) -> String {
    let seconds = max(0, milliseconds) / 1000
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
}

/// The player's only button style: a symbol with a round hover state that
/// gives under the pointer. It stays an `NSButton` for keyboard and VoiceOver.
final class IconButton: NSButton {
    enum Style { case plain, prominent }

    private let symbolView = NSImageView()
    private let backdrop = CALayer()
    private let style: Style
    private let pointSize: CGFloat
    private(set) var symbolName = ""
    private var hovering = false

    /// Symbol color. Prominent buttons use it for the symbol on their disc.
    var tint: NSColor = PlayerTheme.ink { didSet { updateColors() } }

    init(symbol: String, label: String, pointSize: CGFloat, diameter: CGFloat,
         style: Style = .plain) {
        self.style = style
        self.pointSize = pointSize
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        focusRingType = .exterior
        wantsLayer = true
        layer?.masksToBounds = false
        backdrop.cornerRadius = diameter / 2
        layer?.addSublayer(backdrop)
        symbolView.wantsLayer = true
        symbolView.imageScaling = .scaleNone
        symbolView.setAccessibilityElement(false)
        addSubview(symbolView)
        setSymbol(symbol, label: label, animated: false)
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    func setSymbol(_ name: String, label: String, animated: Bool = true) {
        toolTip = label
        setAccessibilityLabel(label)
        guard name != symbolName else { return }
        symbolName = name
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return }
        if #available(macOS 14, *), animated, !PlayerTheme.reduceMotion {
            symbolView.setSymbolImage(image, contentTransition: .replace.downUp)
        } else {
            symbolView.image = image
        }
    }

    /// A short pop that confirms a toggle.
    func pop() {
        guard !PlayerTheme.reduceMotion, let layer else { return }
        let bounce = CAKeyframeAnimation(keyPath: "sublayerTransform")
        bounce.values = [0.7, 1.16, 1].map { NSValue(caTransform3D: centeredScale($0)) }
        bounce.keyTimes = [0, 0.5, 1]
        bounce.timingFunction = PlayerTheme.easeOut
        bounce.duration = 0.36
        layer.add(bounce, forKey: "pop")
    }

    /// Small bars that shoot out when a song is liked.
    func burst() {
        guard !PlayerTheme.reduceMotion, let layer else { return }
        let count = 8
        for index in 0..<count {
            let bar = CALayer()
            bar.bounds = CGRect(x: 0, y: 0, width: 8, height: 3)
            bar.cornerRadius = 1.5
            bar.backgroundColor = resolved(tint)
            bar.opacity = 0
            let angle = 2 * CGFloat.pi * CGFloat(index) / CGFloat(count)
            func point(_ distance: CGFloat) -> CGPoint {
                CGPoint(x: bounds.midX + cos(angle) * distance, y: bounds.midY + sin(angle) * distance)
            }
            bar.transform = CATransform3DMakeRotation(angle, 0, 0, 1)
            layer.addSublayer(bar)
            let move = CABasicAnimation(keyPath: "position")
            move.fromValue = NSValue(point: point(9))
            move.toValue = NSValue(point: point(index % 2 == 0 ? 23 : 18))
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [1, 1, 0]
            let group = CAAnimationGroup()
            group.animations = [move, fade]
            group.duration = 0.5
            group.timingFunction = PlayerTheme.easeOut
            bar.add(group, forKey: "burst")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { bar.removeFromSuperlayer() }
        }
    }

    private func centeredScale(_ scale: CGFloat) -> CATransform3D {
        let x = bounds.midX, y = bounds.midY
        return CATransform3DTranslate(
            CATransform3DScale(CATransform3DMakeTranslation(x, y, 0), scale, scale, 1), -x, -y, 0)
    }

    private func updateColors() {
        symbolView.contentTintColor = tint
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.15)
        switch style {
        case .plain:
            backdrop.backgroundColor = resolved(
                hovering && isEnabled ? PlayerTheme.fill : .clear)
        case .prominent:
            backdrop.backgroundColor = resolved(PlayerTheme.ink)
        }
        CATransaction.commit()
        symbolView.alphaValue = isEnabled ? 1 : 0.4
    }

    override var isEnabled: Bool { didSet { updateColors() } }

    override func layout() {
        super.layout()
        withoutLayerAnimations { backdrop.frame = bounds }
        symbolView.frame = bounds
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways],
                                       owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; updateColors() }
    override func mouseExited(with event: NSEvent) { hovering = false; updateColors() }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        setPressed(true)
        super.mouseDown(with: event)
        setPressed(false)
    }

    private func setPressed(_ pressed: Bool) {
        guard let layer, !PlayerTheme.reduceMotion else { return }
        let target = pressed ? centeredScale(0.88) : CATransform3DIdentity
        let press = PlayerTheme.spring("sublayerTransform", stiffness: 420, damping: 22)
        press.fromValue = layer.presentation()?.sublayerTransform ?? layer.sublayerTransform
        press.toValue = target
        layer.sublayerTransform = target
        layer.add(press, forKey: "press")
        CATransaction.flush()
    }

    /// The symbol must not take pointer events meant for the button.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(ovalIn: bounds).fill() }
}

/// A knobless bar that thickens under the pointer. It is a real slider for
/// keyboard and VoiceOver; pointer drags preview locally and commit once.
final class BarSlider: NSSlider {
    var onPreview: ((Double) -> Void)?
    var onCommit: ((Double) -> Void)?
    private(set) var isUserScrubbing = false
    var tint: NSColor = PlayerTheme.ink { didSet { updateColors() } }

    private let trackLayer = CALayer()
    private let fillLayer = CALayer()
    private var hovering = false

    init() {
        super.init(frame: .zero)
        minValue = 0
        maxValue = 1
        doubleValue = 0
        isContinuous = true
        target = self
        action = #selector(changed)
        wantsLayer = true
        trackLayer.masksToBounds = true
        trackLayer.addSublayer(fillLayer)
        layer?.addSublayer(trackLayer)
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Moves the bar. `over` is how long the movement should take, so regular
    /// updates look continuous instead of stepping.
    func update(fraction: Double, over duration: TimeInterval = 0) {
        guard !isUserScrubbing else { return }
        doubleValue = max(0, min(1, fraction))
        layoutBar(duration: PlayerTheme.reduceMotion ? 0 : duration, linear: true)
    }

    private var barRect: NSRect {
        let height: CGFloat = hovering || isUserScrubbing ? 8 : 5
        return NSRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
    }

    private func layoutBar(duration: TimeInterval, linear: Bool = false) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setDisableActions(duration == 0)
        CATransaction.setAnimationTimingFunction(
            linear ? CAMediaTimingFunction(name: .linear) : PlayerTheme.easeOut)
        let bar = barRect
        trackLayer.frame = bar
        trackLayer.cornerRadius = bar.height / 2
        fillLayer.frame = CGRect(x: 0, y: 0, width: bar.width * doubleValue, height: bar.height)
        CATransaction.commit()
    }

    private func updateColors() {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.6)
        trackLayer.backgroundColor = resolved(PlayerTheme.track)
        fillLayer.backgroundColor = resolved(tint)
        CATransaction.commit()
        alphaValue = isEnabled ? 1 : 0.4
    }

    override var isEnabled: Bool { didSet { updateColors() } }
    override func draw(_ dirtyRect: NSRect) {}
    override func layout() { super.layout(); layoutBar(duration: 0) }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways],
                                       owner: self))
    }
    override func mouseEntered(with event: NSEvent) { setHovering(true) }
    override func mouseExited(with event: NSEvent) { setHovering(false) }
    private func setHovering(_ value: Bool) {
        hovering = value
        layoutBar(duration: PlayerTheme.reduceMotion ? 0 : 0.18)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, bounds.width > 0 else { return }
        isUserScrubbing = true
        scrub(to: event)
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            scrub(to: next)
            if next.type == .leftMouseUp { break }
        }
        isUserScrubbing = false
        layoutBar(duration: PlayerTheme.reduceMotion ? 0 : 0.18)
        onCommit?(doubleValue)
    }

    private func scrub(to event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        doubleValue = Double(max(0, min(1, x / bounds.width)))
        layoutBar(duration: 0)
        onPreview?(doubleValue)
    }

    /// Keyboard and VoiceOver adjustments.
    @objc private func changed() {
        layoutBar(duration: PlayerTheme.reduceMotion ? 0 : 0.18)
        onPreview?(doubleValue)
        onCommit?(doubleValue)
    }

    override var focusRingMaskBounds: NSRect { barRect }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: barRect, xRadius: 4, yRadius: 4).fill()
    }
}

/// The surface behind the player: a tint from the cover with the blurred cover
/// glowing through from the top.
final class AmbientBackgroundView: FlippedView {
    private let glow = CALayer()
    private let glowMask = CAGradientLayer()
    private var artwork: Artwork?
    private(set) var palette = ArtworkPalette.neutral

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        glow.contentsGravity = .resizeAspectFill
        glow.opacity = 0.62
        glow.mask = glowMask
        glowMask.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        glowMask.locations = [0, 0.12, 0.92]
        layer?.addSublayer(glow)
        apply(duration: 0)
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ artwork: Artwork?, animated: Bool) {
        self.artwork = artwork
        palette = artwork?.palette ?? .neutral
        apply(duration: animated ? 0.8 : 0)
    }

    private func apply(duration: TimeInterval) {
        let dark = effectiveAppearance.isDark
        CATransaction.begin()
        CATransaction.setDisableActions(duration == 0)
        CATransaction.setAnimationDuration(duration)
        layer?.backgroundColor = palette.surface(dark: dark).nsColor.cgColor
        if duration > 0 {
            // `backgroundColor` on a view's own layer has no implicit animation.
            for (target, path) in [(layer, "backgroundColor"), (glow as CALayer?, "contents")] {
                guard let target else { continue }
                let fade = CABasicAnimation(keyPath: path)
                fade.fromValue = target.presentation()?.value(forKeyPath: path)
                fade.duration = duration
                target.add(fade, forKey: path)
            }
        }
        glow.contents = dark ? artwork?.darkGlow : artwork?.lightGlow
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        withoutLayerAnimations {
            let height: CGFloat = 430
            glow.frame = CGRect(x: -40, y: 0, width: bounds.width + 80, height: height)
            glowMask.frame = glow.bounds
            glowMask.startPoint = CGPoint(x: 0.5, y: 0)
            glowMask.endPoint = CGPoint(x: 0.5, y: 1)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        apply(duration: 0)
    }
}

/// A one-line message with an action, floating above the lyrics.
final class NoticeCard: FlippedView {
    private let label = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton(title: "", target: nil, action: nil)
    private var action: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.borderWidth = 0.5
        label.font = .systemFont(ofSize: 12)
        label.textColor = PlayerTheme.ink
        label.maximumNumberOfLines = 3
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.target = self
        button.action = #selector(tapped)
        addSubview(label)
        addSubview(button)
        isHidden = true
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    var message: String { label.stringValue }

    /// Shows the message in `area` (superview coordinates), aligned to its bottom.
    func show(_ message: String, actionTitle: String?, in area: NSRect,
              action: (() -> Void)?) {
        self.action = action
        let changed = isHidden || label.stringValue != message
        label.stringValue = message
        button.title = actionTitle ?? ""
        button.isHidden = actionTitle == nil
        button.sizeToFit()
        let buttonWidth = actionTitle == nil ? 0 : button.frame.width + 8
        let textWidth = area.width - 24 - buttonWidth
        let textHeight = ceil(label.sizeThatFits(
            NSSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
        let height = max(textHeight + 18, 38)
        frame = NSRect(x: area.minX, y: area.maxY - height, width: area.width, height: height)
        label.frame = NSRect(x: 12, y: (height - textHeight) / 2, width: textWidth, height: textHeight)
        button.setFrameOrigin(NSPoint(x: area.width - 8 - button.frame.width,
                                      y: (height - button.frame.height) / 2))
        isHidden = false
        guard changed else { return }
        PlayerTheme.enter(self, offset: CGSize(width: 0, height: 10))
        NSAccessibility.post(element: self, notification: .announcementRequested,
                             userInfo: [.announcement: message])
    }

    private func updateColors() {
        layer?.backgroundColor = resolved(PlayerTheme.dynamic(
            light: NSColor(white: 1, alpha: 0.94), dark: NSColor(white: 0.17, alpha: 0.96)))
        layer?.borderColor = resolved(PlayerTheme.hairline)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    @objc private func tapped() { action?() }
}
