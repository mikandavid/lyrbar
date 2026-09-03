import AppKit

private final class CommitAwareSlider: NSSlider {
    var onCommit: (() -> Void)?
    private(set) var isMouseTracking = false

    override func mouseDown(with event: NSEvent) {
        isMouseTracking = true
        super.mouseDown(with: event)
        isMouseTracking = false
        onCommit?()
    }
}

/// A labelled slider packaged as an NSMenuItem.view, with live + commit callbacks.
final class SliderItemView: NSView {
    private let titleLabel = NSTextField(labelWithString: "")
    private let valueLabel = NSTextField(labelWithString: "")
    private let slider = CommitAwareSlider()
    private let format: (Double) -> String
    private let accessibilityName: String
    /// Called continuously while the control is moving. Use for cheap previews.
    var onPreview: ((Double) -> Void)?
    /// Called once after mouse tracking, or once per keyboard adjustment.
    var onChange: ((Double) -> Void)?

    /// Describes both the amount and the visible effect of a lyric offset.
    /// Positive offsets advance the lyric timeline, so lyrics appear earlier.
    static func lyricOffsetDescription(_ value: Double) -> String {
        let milliseconds = Int(value)
        if milliseconds > 0 { return "+\(milliseconds) ms · earlier" }
        if milliseconds < 0 { return "\(milliseconds) ms · later" }
        return "0 ms · unchanged"
    }

    init(title: String, range: ClosedRange<Double>, value: Double, width: CGFloat = 260,
         format: @escaping (Double) -> String) {
        self.format = format
        self.accessibilityName = title
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 54))

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        valueLabel.textColor = .tertiaryLabelColor
        valueLabel.alignment = .right
        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(valueLabel)

        slider.minValue = range.lowerBound
        slider.maxValue = range.upperBound
        slider.doubleValue = value
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(changed)
        slider.onCommit = { [weak self] in self?.commit() }
        slider.setAccessibilityLabel(title)
        slider.setAccessibilityHelp("Use the arrow keys for precise adjustments.")
        slider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(slider)

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: valueLabel.leadingAnchor, constant: -10),
            valueLabel.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            valueLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            slider.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4),
            slider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            slider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            slider.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
        ])
        updateTitle(title)
        baseTitle = title
    }
    required init?(coder: NSCoder) { fatalError() }

    private var baseTitle = ""
    private func updateTitle(_ base: String) {
        titleLabel.stringValue = base
        valueLabel.stringValue = format(slider.doubleValue)
        slider.setAccessibilityLabel(accessibilityName)
        slider.setAccessibilityValueDescription(valueLabel.stringValue)
    }

    @objc private func changed() {
        updateTitle(baseTitle)
        onPreview?(slider.doubleValue)
        // Keyboard and accessibility changes do not enter mouse tracking.
        if !slider.isMouseTracking { onChange?(slider.doubleValue) }
    }

    private func commit() { onChange?(slider.doubleValue) }

    func setValue(_ v: Double) {
        slider.doubleValue = v
        updateTitle(baseTitle)
    }

    var isEnabled: Bool {
        get { slider.isEnabled }
        set {
            slider.isEnabled = newValue
            titleLabel.textColor = newValue ? .secondaryLabelColor : .tertiaryLabelColor
            valueLabel.textColor = .tertiaryLabelColor
        }
    }
}
