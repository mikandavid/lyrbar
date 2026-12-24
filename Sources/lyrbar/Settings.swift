import Foundation

/// Persistent, runtime-tweakable settings backed by a stable preferences
/// domain (so it works for a SwiftPM executable with no app bundle).
final class Settings {
    static let shared = Settings()

    private let defaults: UserDefaults

    private init() {
        self.defaults = .lyrbar
        registerDefaults()
    }

    private func registerDefaults() {
        defaults.register(defaults: [
            Keys.width: 260.0,
            Keys.scrollLongLines: true,
            Keys.globalOffsetMs: 0,
            Keys.lyricLeadMs: 500,
            Keys.provider: LyricsProviderKind.auto.rawValue,
            Keys.port: 8888,
            Keys.pollMs: 5000,
        ])
    }

    enum Keys {
        static let clientId = "clientId"
        static let width = "width"
        static let scrollLongLines = "scrollLongLines"
        static let globalOffsetMs = "globalOffsetMs"
        static let lyricLeadMs = "lyricLeadMs"
        static let autoSync = "autoSync"
        static let provider = "provider"
        static let port = "port"
        static let pollMs = "pollMs"
        static let authorizationVersion = "authorizationVersion"
    }

    var clientId: String? {
        get { defaults.string(forKey: Keys.clientId) }
        set { defaults.set(newValue, forKey: Keys.clientId) }
    }

    /// Status item display width in points (the "menu bar width" slider).
    var width: Double {
        get { defaults.double(forKey: Keys.width) }
        set { defaults.set(min(max(newValue, 120), 700), forKey: Keys.width) }
    }
    static let widthRange: ClosedRange<Double> = 120...700

    /// When enabled, synced lyric lines that exceed the menu bar width pan
    /// across during their active display window. When disabled, they truncate.
    var scrollLongLines: Bool {
        get { defaults.bool(forKey: Keys.scrollLongLines) }
        set { defaults.set(newValue, forKey: Keys.scrollLongLines) }
    }

    /// Range for the per-song lyric offset slider (ms). The value itself lives
    /// in the lyrics store, keyed per track — see `LyricsEngine.currentOffsetMs`.
    static let offsetRange: ClosedRange<Double> = -5000...5000

    /// Experimental: correct lyric timing by listening to the song. Off by default.
    var autoSync: Bool {
        get { defaults.bool(forKey: Keys.autoSync) }
        set { defaults.set(newValue, forKey: Keys.autoSync) }
    }

    /// How long before it is sung a line appears, so there is time to read it.
    /// Unlike the offsets this does not say anything about the lyrics' timing.
    var lyricLeadMs: Int {
        get { min(max(defaults.integer(forKey: Keys.lyricLeadMs), 0), Int(Self.leadRange.upperBound)) }
        set { defaults.set(min(max(newValue, 0), Int(Self.leadRange.upperBound)), forKey: Keys.lyricLeadMs) }
    }
    static let leadRange: ClosedRange<Double> = 0...1500

    /// User-wide lyric timing offset in ms. This composes with each song's
    /// saved offset, so users can set a personal baseline and still tune tracks.
    var globalOffsetMs: Int {
        get { min(max(defaults.integer(forKey: Keys.globalOffsetMs), -5000), 5000) }
        set { defaults.set(min(max(newValue, -5000), 5000), forKey: Keys.globalOffsetMs) }
    }

    var provider: LyricsProviderKind {
        get { LyricsProviderKind(rawValue: defaults.string(forKey: Keys.provider) ?? "") ?? .auto }
        set { defaults.set(newValue.rawValue, forKey: Keys.provider) }
    }

    var port: UInt16 {
        get { UInt16(exactly: defaults.integer(forKey: Keys.port)).flatMap { $0 == 0 ? nil : $0 } ?? 8888 }
        set { defaults.set(Int(newValue), forKey: Keys.port) }
    }

    var pollMs: Int {
        get { max(2000, defaults.integer(forKey: Keys.pollMs)) }
        set { defaults.set(newValue, forKey: Keys.pollMs) }
    }

    var redirectURI: String { "http://127.0.0.1:\(port)/callback" }

    /// Increment when a new required OAuth permission is introduced. Tokens
    /// issued for older scope sets remain in Keychain until a successful
    /// replacement login, but playback is paused so the UI can explain why.
    static let currentAuthorizationVersion = 2

    /// What a login performed by this build grants. It may be ahead of
    /// `currentAuthorizationVersion` when a scope is only needed by an optional
    /// feature, so existing logins keep working without that feature.
    static let grantedAuthorizationVersion = 3

    var authorizationVersion: Int {
        get { defaults.integer(forKey: Keys.authorizationVersion) }
        set { defaults.set(newValue, forKey: Keys.authorizationVersion) }
    }

    var authorizationIsCurrent: Bool {
        authorizationVersion >= Self.currentAuthorizationVersion
    }

    /// Saving to Liked Songs needs `user-library-modify`, added in version 3.
    var canModifyLibrary: Bool { authorizationVersion >= 3 }

    static let scopes = "user-read-currently-playing user-read-playback-state user-modify-playback-state user-top-read user-library-read user-library-modify user-read-recently-played user-read-private playlist-read-private playlist-read-collaborative"
}

enum LyricsProviderKind: String, CaseIterable {
    case auto
    case lrclib
    case netease

    var display: String {
        switch self {
        case .auto: return "Auto (LRCLIB → NetEase)"
        case .lrclib: return "LRCLIB"
        case .netease: return "NetEase"
        }
    }
}

extension UserDefaults {
    static let lyrbarDomain = "com.lyrbar.app"
    /// ~/Library/Preferences/com.lyrbar.app.plist, shared by the app and by
    /// builds run from source. A bundle can't open its own domain by name.
    static var lyrbar: UserDefaults {
        Bundle.main.bundleIdentifier == lyrbarDomain
            ? .standard : UserDefaults(suiteName: lyrbarDomain) ?? .standard
    }
}
