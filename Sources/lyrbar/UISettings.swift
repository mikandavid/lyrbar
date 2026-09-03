import AppKit

enum LyricTextAlignment: String, CaseIterable {
    case leading
    case center

    var title: String {
        switch self {
        case .leading: return "Left"
        case .center: return "Center"
        }
    }

    var appKitValue: NSTextAlignment {
        switch self {
        case .leading: return .left
        case .center: return .center
        }
    }
}

enum MenuBarWidthPreset: CaseIterable {
    case compact
    case standard
    case wide

    var title: String {
        switch self {
        case .compact: return "Compact"
        case .standard: return "Standard"
        case .wide: return "Wide"
        }
    }

    var width: Double {
        switch self {
        case .compact: return 180
        case .standard: return 260
        case .wide: return 380
        }
    }

    static func matching(_ width: Double) -> Self? {
        allCases.first { abs($0.width - width) < 0.5 }
    }
}

/// UI-only preferences that can live in the SwiftPM executable today and move
/// unchanged into the packaged application later.
final class UISettings {
    static let shared = UISettings()

    private enum Key {
        static let lyricFontSize = "lyricFontSize"
        static let lyricAlignment = "lyricAlignment"
        static let followLyrics = "followLyrics"
    }

    private let defaults: UserDefaults

    private init() {
        defaults = UserDefaults(suiteName: "com.lyrbar.app") ?? .standard
        defaults.register(defaults: [
            Key.lyricFontSize: 13.0,
            Key.lyricAlignment: LyricTextAlignment.center.rawValue,
            Key.followLyrics: true,
        ])
    }

    var lyricFontSize: Double {
        get { min(max(defaults.double(forKey: Key.lyricFontSize), 11), 22) }
        set { defaults.set(min(max(newValue, 11), 22), forKey: Key.lyricFontSize) }
    }

    var lyricAlignment: LyricTextAlignment {
        get {
            LyricTextAlignment(rawValue: defaults.string(forKey: Key.lyricAlignment) ?? "") ?? .center
        }
        set { defaults.set(newValue.rawValue, forKey: Key.lyricAlignment) }
    }

    var followLyrics: Bool {
        get { defaults.bool(forKey: Key.followLyrics) }
        set { defaults.set(newValue, forKey: Key.followLyrics) }
    }
}
