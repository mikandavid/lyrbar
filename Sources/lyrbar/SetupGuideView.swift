import AppKit

/// First-run guide in the player. Spotify requires everyone to register their
/// own developer app, so this has to be as short and hard to get wrong as possible.
final class SetupGuideView: NSStackView, NSTextFieldDelegate {
    var onConnect: ((String) -> Void)?
    /// What the bird below the guide thinks of the text in the field.
    var onMood: ((LyrebirdView.Mood) -> Void)?

    private let field = NSTextField()
    private let problem = NSTextField(wrappingLabelWithString: "")
    private let connect = NSButton(title: "Connect Spotify…", target: nil, action: nil)
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)
    private var redirectURI = ""

    /// Spotify Client IDs are 32 hexadecimal digits. Catches a pasted URL, app
    /// name, or half an ID before the browser shows an unhelpful error.
    nonisolated static func clientID(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count == 32, trimmed.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return trimmed
    }

    init(redirectURI: String) {
        self.redirectURI = redirectURI
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 18

        let title = NSTextField(labelWithString: "Set up Lyrbar")
        title.font = PlayerTheme.voiceFont(size: 26)
        title.textColor = PlayerTheme.ink
        let intro = text("Spotify asks everyone to use their own free developer app. You do this once, in about two minutes. Spotify Premium is required.")
        let header = NSStackView(views: [title, intro])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 6

        let dashboard = NSButton(title: "Open Spotify Dashboard", target: self, action: #selector(openDashboard))
        dashboard.bezelStyle = .rounded
        copyButton.target = self
        copyButton.action = #selector(copyRedirect)
        copyButton.setAccessibilityLabel("Copy redirect URI")
        let uri = NSTextField(labelWithString: redirectURI)
        uri.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        uri.textColor = PlayerTheme.ink
        uri.isSelectable = true
        let uriRow = NSStackView(views: [uri, copyButton])
        uriRow.spacing = 8

        field.placeholderString = "Client ID"
        field.setAccessibilityLabel("Spotify Client ID")
        field.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        field.bezelStyle = .roundedBezel
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = self
        field.widthAnchor.constraint(equalToConstant: 300).isActive = true
        problem.font = .systemFont(ofSize: 11)
        problem.textColor = .systemRed
        problem.isHidden = true
        problem.preferredMaxLayoutWidth = 300

        connect.target = self
        connect.action = #selector(connectTapped)
        connect.keyEquivalent = "\r"
        connect.isEnabled = false

        setViews([
            header,
            step(1, "Create an app", "Log in and click Create app. Name and description can be anything. Tick Web API.", [dashboard]),
            step(2, "Add this Redirect URI to it", nil, [uriRow]),
            step(3, "Paste its Client ID", "It is on the app’s page after you save.", [field, problem, connect]),
        ], in: .top)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    private func text(_ string: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: string)
        label.font = .systemFont(ofSize: 12.5)
        label.textColor = PlayerTheme.secondaryInk
        label.isSelectable = false
        return label
    }

    private func step(_ number: Int, _ title: String, _ detail: String?, _ controls: [NSView]) -> NSView {
        let badge = NSImageView(image: NSImage(
            systemSymbolName: "\(number).circle.fill", accessibilityDescription: "Step \(number)")!
            .withSymbolConfiguration(.init(pointSize: 20, weight: .medium))!)
        badge.contentTintColor = PlayerTheme.ink
        badge.setContentHuggingPriority(.required, for: .horizontal)
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 14, weight: .semibold)
        heading.textColor = PlayerTheme.ink
        let body = NSStackView(views: [heading] + [detail.map(text)].compactMap { $0 } + controls)
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 6
        if controls.contains(field) { body.setCustomSpacing(10, after: field) }
        let row = NSStackView(views: [badge, body])
        row.alignment = .top
        row.spacing = 12
        return row
    }

    // MARK: Actions

    func controlTextDidChange(_ notification: Notification) {
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        connect.isEnabled = Self.clientID(from: value) != nil
        // Wait for a whole paste before complaining.
        let wrong = value.count >= 32 && !connect.isEnabled
        problem.stringValue = wrong ? "A Client ID has 32 letters and digits. Do not use the Client secret or a link." : ""
        problem.isHidden = !wrong
        onMood?(connect.isEnabled ? .singing : wrong ? .puzzled : .idle)
    }

    @objc private func openDashboard() { NSWorkspace.shared.open(AppInfo.spotifyDashboard) }

    @objc private func copyRedirect() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(redirectURI, forType: .string)
        copyButton.title = "Copied"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.copyButton.title = "Copy" }
    }

    @objc private func connectTapped() {
        guard let id = Self.clientID(from: field.stringValue) else { return }
        onConnect?(id)
    }
}
