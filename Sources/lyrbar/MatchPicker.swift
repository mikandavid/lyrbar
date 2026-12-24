import AppKit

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
final class MatchPickerController: NSViewController {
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

        let list = MatchListStackView()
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


private final class MatchListStackView: NSStackView {
    override var isFlipped: Bool { true }
}
