import AppKit

/// The animated lyrebird. It shows how things are going at a glance, and answers
/// a click. Purely decorative: everything it expresses is also there as text.
final class LyrebirdView: NSView {
    enum Mood { case idle, singing, searching, puzzled, sleeping }

    private(set) var mood = Mood.idle
    /// Color of the bird, and of the surface that shows through its eye.
    var voice: NSColor = PlayerTheme.ink { didSet { updateColors() } }
    var ground: NSColor = .windowBackgroundColor { didSet { updateColors() } }
    var facesRight = false { didSet { needsLayout = true } }
    var isInteractive = true

    private let canvas = CALayer()          // art coordinates, y pointing down
    private let bird = CALayer()
    private let bars = LyrebirdArt.bars.map { _ in CALayer() }
    private let head = CALayer()            // rides on top of the first bar
    private let beak = CAShapeLayer()
    private let eye = CALayer()
    private let air = CALayer()             // the lines it sings

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        setAccessibilityElement(false)
        let art = LyrebirdArt.bounds
        canvas.anchorPoint = .zero
        canvas.bounds = art
        layer?.addSublayer(canvas)
        bird.anchorPoint = CGPoint(x: 0.5, y: 1)
        bird.bounds = art
        bird.position = CGPoint(x: art.midX, y: art.maxY)
        canvas.addSublayer(bird)
        canvas.addSublayer(air)
        for (index, bar) in bars.enumerated() {
            bar.anchorPoint = CGPoint(x: 0.5, y: 1)
            bar.cornerRadius = LyrebirdArt.barWidth / 2
            bar.bounds = CGRect(origin: .zero, size: LyrebirdArt.bar(index).size)
            bar.position = CGPoint(x: LyrebirdArt.bar(index).midX, y: LyrebirdArt.floor)
            bird.addSublayer(bar)
        }
        beak.path = LyrebirdArt.beakPath
        beak.lineJoin = .round
        beak.lineWidth = LyrebirdArt.beakRounding
        eye.frame = LyrebirdArt.eye
        eye.cornerRadius = LyrebirdArt.eye.height / 2
        head.addSublayer(beak)
        head.addSublayer(eye)
        bird.addSublayer(head)
        updateColors()
        animate()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func updateColors() {
        let color = resolved(voice)
        withoutLayerAnimations {
            bars.forEach { $0.backgroundColor = color }
            beak.fillColor = color
            beak.strokeColor = color
            eye.backgroundColor = resolved(ground)
            air.sublayers?.forEach { $0.backgroundColor = color }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func layout() {
        super.layout()
        let art = LyrebirdArt.bounds
        let scale = min(bounds.width / art.width, bounds.height / art.height)
        let mirrored: CGFloat = facesRight ? -1 : 1
        withoutLayerAnimations {
            // Standing on the lower edge, horizontally centered.
            canvas.setAffineTransform(CGAffineTransform(
                a: scale * mirrored, b: 0, c: 0, d: -scale, tx: 0, ty: 0))
            canvas.position = CGPoint(x: bounds.midX - art.midX * scale * mirrored, y: art.maxY * scale)
        }
    }

    // MARK: Moods

    func setMood(_ mood: Mood) {
        guard mood != self.mood else { return }
        self.mood = mood
        animate()
    }

    /// Core Animation drops animations of views that leave their window.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { animate() }
    }

    /// A bird nobody sees should not cost anything.
    override func viewDidHide() { super.viewDidHide(); animate() }
    override func viewDidUnhide() { super.viewDidUnhide(); animate() }

    /// Heights of the three bars at rest.
    private var pose: [CGFloat] {
        switch mood {
        case .sleeping: return [310, 150, 210]
        case .puzzled: return [430, 170, 250]
        default: return LyrebirdArt.bars.map(\.height)
        }
    }

    private func animate() {
        let pose = pose
        withoutLayerAnimations {
            for layer in bars + [head, beak, eye, bird] { layer.removeAllAnimations() }
            air.sublayers = nil
            for (bar, height) in zip(bars, pose) { bar.bounds.size.height = height }
            head.transform = CATransform3DMakeTranslation(0, LyrebirdArt.floor - pose[0], 0)
            bird.transform = CATransform3DMakeRotation(mood == .puzzled ? 0.12 : 0, 0, 0, 1)
            eye.transform = mood == .sleeping ? CATransform3DMakeScale(1.2, 0.3, 1) : CATransform3DIdentity
        }
        guard !PlayerTheme.reduceMotion, !isHiddenOrHasHiddenAncestor, window != nil else { return }

        switch mood {
        case .idle:
            sway([0, 0, 0], [6, 46, -40], 2.8)
            blink()
        case .singing:
            sway([0, -60, 30], [34, 130, -130], 0.84)
            for index in 0..<3 { sing(after: Double(index) * 0.7, every: 2.1, length: [150, 90, 120][index]) }
            blink()
        case .searching:
            sway([0, 0, 0], [0, 90, -90], 1.2)
            loop(eye, "transform.translation.x", [-14, -14, 22, 22, -14], 2.2, times: [0, 0.4, 0.5, 0.9, 1])
        case .puzzled:
            loop(bird, "transform.rotation.z", [0.12, 0.08, 0.12], 3.2)
            blink()
        case .sleeping:
            sway([0, 0, 0], [16, 12, 14], 4.4)
        }
    }

    /// Bars grow and shrink between two offsets from their pose, the head on top.
    private func sway(_ from: [CGFloat], _ to: [CGFloat], _ duration: TimeInterval) {
        for (index, bar) in bars.enumerated() where from[index] != to[index] {
            let pace = duration * [1, 0.86, 1.14][index]
            let heights = [from[index], to[index], from[index]].map { pose[index] + $0 }
            loop(bar, "bounds.size.height", heights, pace)
            if index == 0 {
                loop(head, "transform.translation.y", heights.map { LyrebirdArt.floor - $0 }, pace)
            }
        }
    }

    private func blink() {
        loop(eye, "transform.scale.y", [1, 1, 0.1, 1, 1], 4.4, times: [0, 0.93, 0.955, 0.98, 1])
    }

    private func loop(_ layer: CALayer, _ keyPath: String, _ values: [CGFloat], _ duration: TimeInterval,
                      times: [NSNumber]? = nil) {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = values
        animation.keyTimes = times
        animation.duration = duration
        animation.repeatCount = .infinity
        animation.timingFunctions = values.dropFirst().map { _ in CAMediaTimingFunction(name: .easeInEaseOut) }
        layer.add(animation, forKey: "loop." + keyPath)
    }

    /// Sends a line of song from the beak; once, or again and again.
    private func sing(after delay: TimeInterval, every interval: TimeInterval? = nil, length: CGFloat) {
        let line = CALayer()
        line.anchorPoint = CGPoint(x: 1, y: 0.5)
        line.bounds = CGRect(x: 0, y: 0, width: length, height: 34)
        line.cornerRadius = 17
        line.backgroundColor = resolved(voice)
        line.position = CGPoint(x: -20, y: 82)
        line.opacity = 0
        air.addSublayer(line)

        let move = CABasicAnimation(keyPath: "position.x")
        move.fromValue = -20
        move.toValue = -260
        let grow = CAKeyframeAnimation(keyPath: "bounds.size.width")
        grow.values = [34, length, length]
        grow.keyTimes = [0, 0.4, 1]
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 0.7, 0.5, 0]
        fade.keyTimes = [0, 0.15, 0.6, 1]
        let group = CAAnimationGroup()
        group.animations = [move, grow, fade]
        group.duration = interval ?? 1
        group.repeatCount = interval == nil ? 1 : .infinity
        group.beginTime = line.convertTime(CACurrentMediaTime(), from: nil) + delay
        line.add(group, forKey: "sing")
        if interval == nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 1) { line.removeFromSuperlayer() }
        }
    }

    // MARK: Interaction

    /// A hop, with the bars following one after the other, and a line of song.
    func chirp() {
        guard !PlayerTheme.reduceMotion else { return }
        for (index, layer) in (bars + [head]).enumerated() {
            let hop = CAKeyframeAnimation(keyPath: "position.y")
            hop.values = [0, 14, -110, 0, -24, 0]
            hop.keyTimes = [0, 0.14, 0.42, 0.7, 0.85, 1]
            hop.duration = 0.56
            hop.isAdditive = true
            hop.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + (index < 3 ? Double(index) * 0.06 : 0)
            layer.add(hop, forKey: "hop")
        }
        sing(after: 0.15, length: 140)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { isInteractive ? super.hitTest(point) : nil }
    override func mouseDown(with event: NSEvent) { chirp() }
}
