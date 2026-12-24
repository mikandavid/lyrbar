import AppKit
import ServiceManagement

/// What Lyrbar is called, which version this is, and where it lives.
@MainActor
enum AppInfo {
    static let repository = URL(string: "https://github.com/mikandavid/lyrbar")!
    static let releases = repository.appendingPathComponent("releases/latest")
    static let issues = repository.appendingPathComponent("issues")
    static let spotifyDashboard = URL(string: "https://developer.spotify.com/dashboard")!

    /// False when run from source with `bin/lyrbar`.
    static let isPackaged = Bundle.main.bundleURL.pathExtension == "app"

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "development build"
    }

    static func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        let text = NSMutableAttributedString(
            string: "Synced Spotify lyrics in your menu bar.\nOpen source under the MIT License.\n",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor])
        text.append(NSAttributedString(
            string: "github.com/mikandavid/lyrbar",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .link: repository]))
        text.append(NSAttributedString(
            string: "\n\nNot affiliated with or endorsed by Spotify.",
            attributes: [.font: NSFont.systemFont(ofSize: 10),
                         .foregroundColor: NSColor.secondaryLabelColor]))
        let centered = NSMutableParagraphStyle()
        centered.alignment = .center
        text.addAttribute(.paragraphStyle, value: centered, range: NSRange(location: 0, length: text.length))
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Lyrbar", .applicationVersion: version, .version: "", .credits: text,
        ])
    }

    /// Never visible for a menu bar app, but Command-V and the other standard
    /// shortcuts only work in text fields through a main menu.
    static func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        func add(_ title: String, _ items: [(String, Selector, String)]) {
            let menu = NSMenu(title: title)
            for (name, action, key) in items { menu.addItem(withTitle: name, action: action, keyEquivalent: key) }
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = menu
            main.addItem(item)
        }
        add("Lyrbar", [("Quit Lyrbar", #selector(NSApplication.terminate(_:)), "q")])
        add("Edit", [
            ("Undo", Selector(("undo:")), "z"), ("Redo", Selector(("redo:")), "Z"),
            ("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
            ("Paste", #selector(NSText.paste(_:)), "v"),
            ("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        add("Window", [("Close", #selector(NSWindow.performClose(_:)), "w"),
                       ("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")])
        return main
    }
}

/// Opening Lyrbar at login. Needs the packaged app: macOS registers an app
/// bundle, not a program built from source.
enum LaunchAtLogin {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    /// The user switched Lyrbar off in System Settings, which has to be undone there.
    static var needsApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    static func set(_ enabled: Bool) throws {
        if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }
    static func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }
}
